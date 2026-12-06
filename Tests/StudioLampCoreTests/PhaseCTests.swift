import XCTest
@testable import StudioLampCore

final class PhaseCTests: XCTestCase {

    // MARK: - 1. events.json の読み取り（正常系／未知state／期限切れ／壊れたJSON／ファイル無し）

    func testEventsFileNormalParsing() throws {
        let json = """
        {
          "version": 1,
          "sessions": {
            "session-alpha": {
              "state": "waiting_permission",
              "source": "claude-code",
              "updatedAt": "2026-11-07T15:00:00+09:00",
              "ttl": 300
            },
            "session-beta": {
              "state": "waiting_input",
              "source": "test-runner",
              "updatedAt": "2026-11-07T15:01:00.500+09:00",
              "ttl": 600
            }
          }
        }
        """
        let data = Data(json.utf8)
        let now = EventsFileParser.parseDate("2026-11-07T15:02:00+09:00")!

        let entries = try EventsFileParser.parse(data: data, now: now)
        XCTAssertEqual(entries.count, 2)

        guard let alpha = entries.first(where: { $0.sessionID == "session-alpha" }) else {
            XCTFail("session-alpha not found")
            return
        }
        XCTAssertEqual(alpha.state, .waitingPermission)
        XCTAssertEqual(alpha.source, "claude-code")
        XCTAssertEqual(alpha.channel, .file)
        XCTAssertEqual(alpha.expiresAt.timeIntervalSince(alpha.updatedAt), 300, accuracy: 0.001)

        guard let beta = entries.first(where: { $0.sessionID == "session-beta" }) else {
            XCTFail("session-beta not found")
            return
        }
        XCTAssertEqual(beta.state, .waitingInput)
        XCTAssertEqual(beta.source, "test-runner")
        XCTAssertEqual(beta.channel, .file)
        XCTAssertEqual(beta.expiresAt.timeIntervalSince(beta.updatedAt), 600, accuracy: 0.001)
    }

    func testEventsFileAcceptsIdleAndValidPatternOverride() throws {
        let json = #"{"version":1,"sessions":{"idle-session":{"state":"idle","updatedAt":"2026-11-07T15:00:00+09:00","ttl":60,"pattern":{"mode":"pulse","periodSec":2.5,"curve":"asym","minLevel":0.1,"attackRatio":0.2}}}}"#
        let now = EventsFileParser.parseDate("2026-11-07T15:00:01+09:00")!
        let entries = try EventsFileParser.parse(data: Data(json.utf8), now: now)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].state, .idle)
        XCTAssertEqual(entries[0].pattern?.periodSec, 2.5)
        XCTAssertEqual(entries[0].pattern?.curve, .asym)

        let engine = LampEngine(clock: { now })
        engine.syncFileSessions(entries)
        XCTAssertEqual(engine.snapshot().pattern?.periodSec, 2.5)
    }

    func testInvalidSessionPatternFallsBackToStatePattern() throws {
        let json = #"{"version":1,"sessions":{"bad-pattern":{"state":"waiting_input","updatedAt":"2026-11-07T15:00:00+09:00","pattern":{"mode":"pulse","periodSec":0.01,"curve":"sine"}}}}"#
        let entries = try EventsFileParser.parse(
            data: Data(json.utf8),
            now: EventsFileParser.parseDate("2026-11-07T15:00:01+09:00")!
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertNil(entries[0].pattern)
    }

    func testEventsFileUnknownStateIgnored() throws {
        let json = """
        {
          "version": 1,
          "sessions": {
            "invalid-state": {
              "state": "unknown_random_state",
              "source": "agent",
              "updatedAt": "2026-11-07T15:00:00+09:00"
            },
            "base-state-ignored": {
              "state": "base",
              "source": "agent",
              "updatedAt": "2026-11-07T15:00:00+09:00"
            },
            "valid-state": {
              "state": "error",
              "source": "agent",
              "updatedAt": "2026-11-07T15:00:00+09:00"
            }
          }
        }
        """
        let data = Data(json.utf8)
        let now = EventsFileParser.parseDate("2026-11-07T15:01:00+09:00")!
        let entries = try EventsFileParser.parse(data: data, now: now)

        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.sessionID, "valid-state")
        XCTAssertEqual(entries.first?.state, .error)
    }

    func testEventsFileExpiredSessionsIgnored() throws {
        let json = """
        {
          "version": 1,
          "sessions": {
            "expired-item": {
              "state": "waiting_permission",
              "source": "claude-code",
              "updatedAt": "2026-11-07T15:00:00+09:00",
              "ttl": 60
            },
            "active-item": {
              "state": "waiting_permission",
              "source": "claude-code",
              "updatedAt": "2026-11-07T15:00:00+09:00",
              "ttl": 3600
            }
          }
        }
        """
        let data = Data(json.utf8)
        // 15:05:00 なので ttl 60 は期限切れ、ttl 3600 は有効
        let now = EventsFileParser.parseDate("2026-11-07T15:05:00+09:00")!
        let entries = try EventsFileParser.parse(data: data, now: now)

        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.sessionID, "active-item")
    }

    func testEventsFileMissingTTLUsesDefault() throws {
        let json = """
        {
          "version": 1,
          "sessions": {
            "perm": {
              "state": "waiting_permission",
              "updatedAt": "2026-11-07T15:00:00+09:00"
            },
            "err": {
              "state": "error",
              "updatedAt": "2026-11-07T15:00:00+09:00"
            },
            "fin": {
              "state": "finished",
              "updatedAt": "2026-11-07T15:00:00+09:00"
            }
          }
        }
        """
        let data = Data(json.utf8)
        let now = EventsFileParser.parseDate("2026-11-07T15:00:10+09:00")!
        let entries = try EventsFileParser.parse(data: data, now: now)

        guard let perm = entries.first(where: { $0.sessionID == "perm" }),
              let err = entries.first(where: { $0.sessionID == "err" }),
              let fin = entries.first(where: { $0.sessionID == "fin" }) else {
            XCTFail("entries missing")
            return
        }
        XCTAssertEqual(perm.expiresAt.timeIntervalSince(perm.updatedAt), LampState.waitingPermission.defaultTTL, accuracy: 0.001)
        XCTAssertEqual(err.expiresAt.timeIntervalSince(err.updatedAt), LampState.error.defaultTTL, accuracy: 0.001)
        XCTAssertEqual(fin.expiresAt.timeIntervalSince(fin.updatedAt), LampState.finished.defaultTTL, accuracy: 0.001)
    }

    func testEventsFileFinishedCappedAt30Seconds() throws {
        let json = """
        {
          "version": 1,
          "sessions": {
            "fin-long": {
              "state": "finished",
              "updatedAt": "2026-11-07T15:00:00+09:00",
              "ttl": 9999
            }
          }
        }
        """
        let data = Data(json.utf8)
        let now = EventsFileParser.parseDate("2026-11-07T15:00:05+09:00")!
        let entries = try EventsFileParser.parse(data: data, now: now)

        guard let fin = entries.first else {
            XCTFail("fin not found")
            return
        }
        XCTAssertEqual(fin.expiresAt.timeIntervalSince(fin.updatedAt), 30, accuracy: 0.001)
    }

    func testEventsFileCorruptedJSONThrows() {
        let broken = Data("{ version: 1, broken json".utf8)
        XCTAssertThrowsError(try EventsFileParser.parse(data: broken))

        let invalidVersion = Data("{\"version\": 2, \"sessions\": {}}".utf8)
        XCTAssertThrowsError(try EventsFileParser.parse(data: invalidVersion))
    }

    // MARK: - 2. 両チャンネルの優先度統合と名前空間分離

    func testDualChannelPriorityIntegration() throws {
        let engine = LampEngine()

        // ソケット入力: waiting_input (優先度 2)
        try engine.postEvent(state: .waitingInput, source: "cli", session: "s-socket", channel: .socket)
        XCTAssertEqual(engine.snapshot().state, .waitingInput)

        // ファイル入力: waiting_permission (優先度 3)
        let now = Date()
        let fileEntry = SessionEntry(
            sessionID: "s-file",
            state: .waitingPermission,
            source: "claude-code",
            startedAt: now,
            updatedAt: now,
            expiresAt: now.addingTimeInterval(300),
            channel: .file
        )
        engine.syncFileSessions([fileEntry])

        // 両チャンネル通した最高優先度: waiting_permission (3 > 2)
        let snap1 = engine.snapshot()
        XCTAssertEqual(snap1.state, .waitingPermission)
        XCTAssertEqual(snap1.sessions.count, 2)

        // ソケット入力に error (優先度 3) が追加された場合
        // 同優先度 (waitingPermission と error) は tieBreakOrder で waiting_permission が優先
        try engine.postEvent(state: .error, source: "cli", session: "s-socket-err", channel: .socket)
        let snap2 = engine.snapshot()
        XCTAssertEqual(snap2.state, .waitingPermission)

        // ファイル入力が解除（空で同期）されたら、ソケット側の最高優先度 error が勝つ
        engine.syncFileSessions([])
        let snap3 = engine.snapshot()
        XCTAssertEqual(snap3.state, .error)
        XCTAssertEqual(snap3.sessions.count, 2)
    }

    func testDualChannelSameSessionIDDistinct() throws {
        let engine = LampEngine()

        // 同じセッションID "session-123" がソケットとファイルの両方で使われた場合
        try engine.postEvent(state: .waitingInput, source: "cli", session: "session-123", channel: .socket)

        let now = Date()
        let fileEntry = SessionEntry(
            sessionID: "session-123",
            state: .waitingPermission,
            source: "claude-code",
            startedAt: now,
            updatedAt: now,
            expiresAt: now.addingTimeInterval(300),
            channel: .file
        )
        engine.syncFileSessions([fileEntry])

        // 名前空間が分かれており、2件として認識される
        let snapshot = engine.snapshot()
        XCTAssertEqual(snapshot.sessions.count, 2)

        // ソケットの clear はソケット側だけを消し、ファイル側は残る
        XCTAssertTrue(engine.clearSession("session-123", channel: .socket))
        let afterClear = engine.snapshot()
        XCTAssertEqual(afterClear.sessions.count, 1)
        XCTAssertEqual(afterClear.sessions.first?.sessionID, "session-123")
        XCTAssertEqual(afterClear.sessions.first?.channel, .file)
        XCTAssertEqual(afterClear.state, .waitingPermission)
    }

    func testFileSessionLifecycleRecordsHistory() {
        let engine = LampEngine()
        let now = Date()

        let entry1 = SessionEntry(
            sessionID: "f1",
            state: .waitingPermission,
            source: "claude-code",
            startedAt: now,
            updatedAt: now,
            expiresAt: now.addingTimeInterval(300),
            channel: .file
        )
        engine.syncFileSessions([entry1])

        XCTAssertEqual(engine.history.first?.action, .event)
        XCTAssertEqual(engine.history.first?.session, "f1")
        XCTAssertEqual(engine.history.first?.channel, .file)

        // f1 を落として f2 を追加
        let entry2 = SessionEntry(
            sessionID: "f2",
            state: .waitingInput,
            source: "claude-code",
            startedAt: now,
            updatedAt: now,
            expiresAt: now.addingTimeInterval(300),
            channel: .file
        )
        engine.syncFileSessions([entry2])

        // 直近は f2 event、その前は f1 clear
        XCTAssertEqual(engine.history[0].action, .event)
        XCTAssertEqual(engine.history[0].session, "f2")
        XCTAssertEqual(engine.history[1].action, .clear)
        XCTAssertEqual(engine.history[1].session, "f1")
    }

    // MARK: - 3. patterns.json の読み取り（各モードの波形サンプル値、範囲外の個別フォールバック、ファイル無し＝既定）

    func testPatternWaveformSteady() {
        let steady = PatternConfig(mode: .steady)
        XCTAssertEqual(steady.waveform(elapsed: 0), 1.0)
        XCTAssertEqual(steady.waveform(elapsed: 10), 1.0)
        XCTAssertEqual(steady.waveform(elapsed: 100), 1.0)
    }

    func testPatternWaveformPulseSine() {
        let pulse = PatternConfig(mode: .pulse, periodSec: 2.0, curve: .sine, minLevel: 0.0)
        XCTAssertEqual(pulse.waveform(elapsed: 0.0), 0.0, accuracy: 0.001)
        XCTAssertEqual(pulse.waveform(elapsed: 0.5), 0.5, accuracy: 0.001)
        XCTAssertEqual(pulse.waveform(elapsed: 1.0), 1.0, accuracy: 0.001)
        XCTAssertEqual(pulse.waveform(elapsed: 1.5), 0.5, accuracy: 0.001)
        XCTAssertEqual(pulse.waveform(elapsed: 2.0), 0.0, accuracy: 0.001)
    }

    func testPatternWaveformPulseTriangle() {
        let triangle = PatternConfig(mode: .pulse, periodSec: 2.0, curve: .triangle, minLevel: 0.0)
        XCTAssertEqual(triangle.waveform(elapsed: 0.0), 0.0, accuracy: 0.001)
        XCTAssertEqual(triangle.waveform(elapsed: 0.5), 0.5, accuracy: 0.001)
        XCTAssertEqual(triangle.waveform(elapsed: 1.0), 1.0, accuracy: 0.001)
        XCTAssertEqual(triangle.waveform(elapsed: 1.5), 0.5, accuracy: 0.001)
        XCTAssertEqual(triangle.waveform(elapsed: 2.0), 0.0, accuracy: 0.001)
    }

    func testPatternWaveformPulseSquare() {
        let square = PatternConfig(mode: .pulse, periodSec: 2.0, curve: .square, minLevel: 0.0)
        XCTAssertEqual(square.waveform(elapsed: 0.0), 1.0, accuracy: 0.001)
        XCTAssertEqual(square.waveform(elapsed: 0.99), 1.0, accuracy: 0.001)
        XCTAssertEqual(square.waveform(elapsed: 1.0), 0.0, accuracy: 0.001)
        XCTAssertEqual(square.waveform(elapsed: 1.99), 0.0, accuracy: 0.001)
        XCTAssertEqual(square.waveform(elapsed: 2.01), 1.0, accuracy: 0.001)
    }

    func testPatternWaveformPulseAsym() {
        // period 2.0s、attackRatio 0.25 → 立ち上がり 0.5 秒、減衰 1.5 秒
        let asym = PatternConfig(mode: .pulse, periodSec: 2.0, curve: .asym, minLevel: 0.0, attackRatio: 0.25)
        // 境界値：開始 0、attack 境界（0.5s）で 1.0、周期境界（2.0s）で 0 に戻る
        XCTAssertEqual(asym.waveform(elapsed: 0.0), 0.0, accuracy: 0.001)
        XCTAssertEqual(asym.waveform(elapsed: 0.5), 1.0, accuracy: 0.001)
        XCTAssertEqual(asym.waveform(elapsed: 2.0), 0.0, accuracy: 0.001)
        // 立ち上がり区間は単調増加し、smoothstep の中点（0.25s）で 0.5
        XCTAssertEqual(asym.waveform(elapsed: 0.25), 0.5, accuracy: 0.001)
        XCTAssertLessThan(asym.waveform(elapsed: 0.1), asym.waveform(elapsed: 0.25))
        XCTAssertLessThan(asym.waveform(elapsed: 0.25), asym.waveform(elapsed: 0.4))
        // 減衰区間は単調減少し、smoothstep の中点（1.25s）で 0.5
        XCTAssertEqual(asym.waveform(elapsed: 1.25), 0.5, accuracy: 0.001)
        XCTAssertGreaterThan(asym.waveform(elapsed: 0.75), asym.waveform(elapsed: 1.25))
        XCTAssertGreaterThan(asym.waveform(elapsed: 1.25), asym.waveform(elapsed: 1.75))
        // 減衰は立ち上がりより緩やか：同じ時間幅（0.25s）での変化量は減衰側が小さい
        let riseDelta = asym.waveform(elapsed: 0.25) - asym.waveform(elapsed: 0.0)
        let decayDelta = asym.waveform(elapsed: 0.5) - asym.waveform(elapsed: 0.75)
        XCTAssertGreaterThan(riseDelta, decayDelta)
    }

    func testPatternWaveformPulseAsymDefaultAttackRatio() {
        // attackRatio 省略時は既定 0.2。period 2.0s なら 0.4s でピークに達する
        let asym = PatternConfig(mode: .pulse, periodSec: 2.0, curve: .asym, minLevel: 0.0)
        XCTAssertEqual(asym.waveform(elapsed: 0.0), 0.0, accuracy: 0.001)
        XCTAssertEqual(asym.waveform(elapsed: 0.4), 1.0, accuracy: 0.001)
        XCTAssertEqual(asym.waveform(elapsed: 2.0), 0.0, accuracy: 0.001)
    }

    func testPatternWaveformPulseAsymMinLevel() {
        // minLevel の扱いは他の curve と同じ（下限引き上げ）
        let asym = PatternConfig(mode: .pulse, periodSec: 2.0, curve: .asym, minLevel: 0.3, attackRatio: 0.25)
        XCTAssertEqual(asym.waveform(elapsed: 0.0), 0.3, accuracy: 0.001)
        XCTAssertEqual(asym.waveform(elapsed: 0.5), 1.0, accuracy: 0.001)
    }

    func testPatternWaveformPulseMinLevel() {
        let pulse = PatternConfig(mode: .pulse, periodSec: 2.0, curve: .sine, minLevel: 0.3)
        // 下限が 0.3、上限が 1.0
        XCTAssertEqual(pulse.waveform(elapsed: 0.0), 0.3, accuracy: 0.001)
        XCTAssertEqual(pulse.waveform(elapsed: 1.0), 1.0, accuracy: 0.001)
        XCTAssertEqual(pulse.waveform(elapsed: 0.5), 0.3 + 0.7 * 0.5, accuracy: 0.001)
    }

    func testPatternWaveformBlinkRepeatTrue() {
        let blink = PatternConfig(mode: .blink, count: 2, onSec: 0.2, offSec: 0.1, pauseSec: 0.4, repeatBlink: true)
        // 1組 = (0.2 + 0.1) * 2 = 0.6 秒。pause 0.4 秒で周期 1.0 秒。
        XCTAssertEqual(blink.waveform(elapsed: 0.1), 1.0, accuracy: 0.001) // 1回目点灯
        XCTAssertEqual(blink.waveform(elapsed: 0.25), 0.0, accuracy: 0.001) // 1回目消灯
        XCTAssertEqual(blink.waveform(elapsed: 0.4), 1.0, accuracy: 0.001) // 2回目点灯
        XCTAssertEqual(blink.waveform(elapsed: 0.55), 0.0, accuracy: 0.001) // 2回目消灯
        XCTAssertEqual(blink.waveform(elapsed: 0.7), 0.0, accuracy: 0.001) // pause
        XCTAssertEqual(blink.waveform(elapsed: 1.1), 1.0, accuracy: 0.001) // 次の周期の1回目点灯
    }

    func testPatternWaveformBlinkRepeatFalse() {
        let blink = PatternConfig(mode: .blink, count: 2, onSec: 0.2, offSec: 0.1, pauseSec: 0.0, repeatBlink: false)
        // 2回点滅後は定常点灯 1.0
        XCTAssertEqual(blink.waveform(elapsed: 0.1), 1.0, accuracy: 0.001)
        XCTAssertEqual(blink.waveform(elapsed: 0.25), 0.0, accuracy: 0.001)
        XCTAssertEqual(blink.waveform(elapsed: 0.4), 1.0, accuracy: 0.001)
        XCTAssertEqual(blink.waveform(elapsed: 0.55), 0.0, accuracy: 0.001)
        XCTAssertEqual(blink.waveform(elapsed: 0.8), 1.0, accuracy: 0.001) // steady 復帰
        XCTAssertEqual(blink.waveform(elapsed: 10.0), 1.0, accuracy: 0.001)
    }

    func testPatternDefaultReproducesExistingLook() {
        let table = PatternTable.default

        // waitingPermission: sine pulse 1.0s
        XCTAssertEqual(table.waitingPermission.waveform(elapsed: 0.0), 0.0, accuracy: 0.001)
        XCTAssertEqual(table.waitingPermission.waveform(elapsed: 0.5), 1.0, accuracy: 0.001)

        // waitingInput: sine pulse 4.0s
        XCTAssertEqual(table.waitingInput.waveform(elapsed: 0.0), 0.0, accuracy: 0.001)
        XCTAssertEqual(table.waitingInput.waveform(elapsed: 2.0), 1.0, accuracy: 0.001)

        // error: 3 blinks (on 0.15s, off 0.25s), pause 1.2s
        XCTAssertEqual(table.error.waveform(elapsed: 0.05), 1.0, accuracy: 0.001)
        XCTAssertEqual(table.error.waveform(elapsed: 0.20), 0.0, accuracy: 0.001)
        XCTAssertEqual(table.error.waveform(elapsed: 1.3), 0.0, accuracy: 0.001)

        // finished: 2 blinks (on 0.15s, off 0.05s), then steady 1.0
        XCTAssertEqual(table.finished.waveform(elapsed: 0.05), 1.0, accuracy: 0.001)
        XCTAssertEqual(table.finished.waveform(elapsed: 0.17), 0.0, accuracy: 0.001)
        XCTAssertEqual(table.finished.waveform(elapsed: 1.0), 1.0, accuracy: 0.001)

        // base: steady 1.0
        XCTAssertEqual(table.base.waveform(elapsed: 5.0), 1.0, accuracy: 0.001)
    }

    func testPatternsOutOfRangeIndividualFallback() throws {
        let json = """
        {
          "version": 1,
          "patterns": {
            "waiting_permission": {
              "mode": "pulse",
              "periodSec": 0.0001,
              "curve": "sine",
              "minLevel": 0.0
            },
            "waiting_input": {
              "mode": "pulse",
              "periodSec": 2.5,
              "curve": "triangle",
              "minLevel": 0.1
            },
            "error": {
              "mode": "blink",
              "count": 99,
              "onSec": 0.1,
              "offSec": 0.1,
              "pauseSec": 0.5,
              "repeat": true
            }
          }
        }
        """
        let data = Data(json.utf8)
        let table = try PatternsFileParser.parse(data: data)

        // waiting_permission は periodSec 0.0001 が範囲外（< 0.1）のため既定 (period 1.0) にフォールバック
        XCTAssertEqual(table.waitingPermission.periodSec, 1.0)
        XCTAssertEqual(table.waitingPermission.curve, .sine)

        // waiting_input は正常値なのでカスタムが適用される
        XCTAssertEqual(table.waitingInput.periodSec, 2.5)
        XCTAssertEqual(table.waitingInput.curve, .triangle)
        XCTAssertEqual(table.waitingInput.minLevel, 0.1)

        // error は count 99 が範囲外（> 10）のため既定 (count 3) にフォールバック
        XCTAssertEqual(table.error.count, 3)

        // 書かれていない finished, base は既定
        XCTAssertEqual(table.finished.count, 2)
        XCTAssertEqual(table.base.mode, .steady)
    }

    func testPatternsAsymAttackRatioOutOfRangeFallback() throws {
        let json = """
        {
          "version": 1,
          "patterns": {
            "waiting_permission": {
              "mode": "pulse",
              "periodSec": 1.5,
              "curve": "asym",
              "minLevel": 0.0,
              "attackRatio": 0.9
            },
            "waiting_input": {
              "mode": "pulse",
              "periodSec": 3.0,
              "curve": "asym",
              "minLevel": 0.0,
              "attackRatio": 0.3
            },
            "error": {
              "mode": "pulse",
              "periodSec": 2.0,
              "curve": "asym",
              "minLevel": 0.0,
              "attackRatio": 0.01
            }
          }
        }
        """
        let table = try PatternsFileParser.parse(data: Data(json.utf8))

        // attackRatio 0.9 は範囲外（> 0.5）のため既定（sine、周期 1.0）にフォールバック
        XCTAssertEqual(table.waitingPermission.curve, .sine)
        XCTAssertEqual(table.waitingPermission.periodSec, 1.0)

        // attackRatio 0.3 は範囲内なのでカスタムが適用される
        XCTAssertEqual(table.waitingInput.curve, .asym)
        XCTAssertEqual(table.waitingInput.periodSec, 3.0)
        XCTAssertEqual(table.waitingInput.attackRatio, 0.3)

        // attackRatio 0.01 は範囲外（< 0.05）のため既定（blink）にフォールバック
        XCTAssertEqual(table.error.mode, .blink)
        XCTAssertEqual(table.error.count, 3)
    }

    func testPatternsCorruptedJSONThrows() {
        let broken = Data("{ version: 1, invalid".utf8)
        XCTAssertThrowsError(try PatternsFileParser.parse(data: broken))
    }

    // MARK: - 4. アトミック差し替え後の再読み込み（FileWatcher）

    func testFileWatcherAtomicReplacement() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioLampWatchTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetFile = tempDir.appendingPathComponent("events.json")
        let expectation = expectation(description: "FileWatcher triggered after atomic replacement")
        expectation.expectedFulfillmentCount = 1

        let watcher = FileWatcher(fileURL: targetFile, debounceMs: 50) {
            expectation.fulfill()
        }
        watcher.start()
        defer { watcher.stop() }

        // 少し待ってから、一時ファイル経由でリネーム（アトミック差し替え）
        Thread.sleep(forTimeInterval: 0.05)
        let tmpFile = tempDir.appendingPathComponent("events.tmp")
        try Data("test-data".utf8).write(to: tmpFile)
        try FileManager.default.moveItem(at: tmpFile, to: targetFile)

        wait(for: [expectation], timeout: 2.0)
    }

    func testPatternsAtomicReplacement() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioLampPatternsWatchTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetFile = tempDir.appendingPathComponent("patterns.json")
        let expectation = expectation(description: "FileWatcher triggered for patterns after atomic replacement")
        expectation.expectedFulfillmentCount = 1

        let watcher = FileWatcher(fileURL: targetFile, debounceMs: 50) {
            expectation.fulfill()
        }
        watcher.start()
        defer { watcher.stop() }

        Thread.sleep(forTimeInterval: 0.05)
        let tmpFile = tempDir.appendingPathComponent("patterns.tmp")
        try Data("test-pattern-data".utf8).write(to: tmpFile)
        try FileManager.default.moveItem(at: tmpFile, to: targetFile)

        wait(for: [expectation], timeout: 2.0)
    }

    // MARK: - 5. LampController との統合テスト

    func testLampControllerPatternsFileReload() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioLampCtrlPatternsTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let patternsURL = tempDir.appendingPathComponent("patterns.json")
        setenv("STUDIOLAMP_PATTERNS_FILE", patternsURL.path, 1)
        defer { unsetenv("STUDIOLAMP_PATTERNS_FILE") }

        let controller = LampController(backend: MockLEDBackend())

        // ファイル無し時は既定
        controller.reloadPatternsFile()
        XCTAssertEqual(controller.patternMode, "default")
        XCTAssertEqual(controller.buildStatus().patternMode, "default")

        // カスタムパターン書き込み
        let customJSON = """
        {
          "version": 1,
          "patterns": {
            "waiting_permission": {
              "mode": "pulse",
              "periodSec": 0.5,
              "curve": "square",
              "minLevel": 0.2
            }
          }
        }
        """
        try Data(customJSON.utf8).write(to: patternsURL)
        controller.reloadPatternsFile()

        XCTAssertEqual(controller.patternMode, "custom")
        XCTAssertEqual(controller.buildStatus().patternMode, "custom")
        XCTAssertEqual(controller.patternTable.waitingPermission.periodSec, 0.5)
        XCTAssertEqual(controller.patternTable.waitingPermission.curve, .square)
        XCTAssertEqual(controller.patternTable.waitingPermission.minLevel, 0.2)

        // 壊れた JSON が書き込まれた場合は直前状態（custom）を維持
        try Data("corrupted json".utf8).write(to: patternsURL)
        controller.reloadPatternsFile()
        XCTAssertEqual(controller.patternMode, "custom")
        XCTAssertEqual(controller.patternTable.waitingPermission.periodSec, 0.5)

        // ファイル削除時は既定に戻る
        try FileManager.default.removeItem(at: patternsURL)
        controller.reloadPatternsFile()
        XCTAssertEqual(controller.patternMode, "default")
    }

    func testLampControllerEventsFileReload() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioLampCtrlEventsTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let eventsURL = tempDir.appendingPathComponent("events.json")
        setenv("STUDIOLAMP_EVENTS_FILE", eventsURL.path, 1)
        defer { unsetenv("STUDIOLAMP_EVENTS_FILE") }

        let controller = LampController(backend: MockLEDBackend())

        // ファイル無し時はセッション 0 件
        controller.reloadEventsFile()
        XCTAssertEqual(controller.buildStatus().sessions.count, 0)

        // events.json を配置
        let updatedStr = LampProtocol.isoString(Date())!
        let json = """
        {
          "version": 1,
          "sessions": {
            "claude-task-1": {
              "state": "waiting_permission",
              "source": "claude-code",
              "updatedAt": "\(updatedStr)",
              "ttl": 600
            }
          }
        }
        """
        try Data(json.utf8).write(to: eventsURL)
        controller.reloadEventsFile()

        let status = controller.buildStatus()
        XCTAssertEqual(status.sessions.count, 1)
        XCTAssertEqual(status.sessions.first?.session, "claude-task-1")
        XCTAssertEqual(status.sessions.first?.channel, "file")
        XCTAssertEqual(status.sessions.first?.source, "claude-code")
        XCTAssertEqual(status.display, "waiting_permission")

        // 壊れた JSON に差し替わっても直前のセッションが維持される
        try Data("corrupted json".utf8).write(to: eventsURL)
        controller.reloadEventsFile()
        XCTAssertEqual(controller.buildStatus().sessions.count, 1)

        // ファイル削除でセッションが空になる
        try FileManager.default.removeItem(at: eventsURL)
        controller.reloadEventsFile()
        XCTAssertEqual(controller.buildStatus().sessions.count, 0)
    }
}
