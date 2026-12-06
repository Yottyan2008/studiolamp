import XCTest
@testable import StudioLampCore

/// 返答待ちタイマーのテスト。
final class ResponseTimerTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: 設定

    func testRoundMinutesToFiveMinuteSteps() {
        XCTAssertEqual(ResponseTimerSettings.roundMinutes(50), 50)
        XCTAssertEqual(ResponseTimerSettings.roundMinutes(52), 50)
        XCTAssertEqual(ResponseTimerSettings.roundMinutes(53), 55)
        XCTAssertEqual(ResponseTimerSettings.roundMinutes(1), 5)
        XCTAssertEqual(ResponseTimerSettings.roundMinutes(999), 120)
    }

    func testFolderOverrideLongestPrefixAndSubfolders() {
        var s = ResponseTimerSettings()
        s.folders = [
            "/Users/x/proj": FolderTimerOverride(enabled: true, minutes: 30),
            "/Users/x/proj/quiet": FolderTimerOverride(enabled: false),
            "/Users/x/short": FolderTimerOverride(enabled: true, minutes: nil),
        ]
        XCTAssertEqual(s.minutes(for: "/Users/x/proj"), 30)
        XCTAssertEqual(s.minutes(for: "/Users/x/proj/Sources/Core"), 30, "サブフォルダにも効く")
        XCTAssertNil(s.minutes(for: "/Users/x/proj/quiet/deep"), "より長い一致の OFF が勝つ")
        XCTAssertEqual(s.minutes(for: "/Users/x/proj2"), 50, "名前の前方一致だけでは別フォルダ扱い")
        XCTAssertEqual(s.minutes(for: "/Users/x/short"), 50, "minutes 省略は全体の既定")
        XCTAssertEqual(s.minutes(for: "/elsewhere"), 50)

        s.enabled = false
        XCTAssertNil(s.minutes(for: "/Users/x/proj"), "全体 OFF")
    }

    func testConfigWithoutTimerUsesDefaultsAndRoundTrips() throws {
        let legacy = #"{"baseBrightness":255,"representativeTemperature":"ssdMax","touch":{"enabled":true}}"#
        let config = try JSONDecoder().decode(LampConfig.self, from: Data(legacy.utf8)).sanitized()
        XCTAssertEqual(config.responseTimer, ResponseTimerSettings())
        XCTAssertEqual(config.responseTimer.defaultMinutes, 50)
        XCTAssertTrue(config.responseTimer.soundEnabled)

        let custom = #"""
        {"baseBrightness":10,"responseTimer":{"enabled":true,"defaultMinutes":42,"soundEnabled":false,
         "soundIntervalMinutes":0,"soundName":"Ping","folders":{"~/proj/":{"enabled":false},"relative":{"minutes":5}},
         "future":1}}
        """#
        let decoded = try JSONDecoder().decode(LampConfig.self, from: Data(custom.utf8)).sanitized()
        let timer = decoded.responseTimer
        XCTAssertEqual(timer.defaultMinutes, 40, "5分単位に丸める")
        XCTAssertEqual(timer.soundIntervalMinutes, 1, "間隔は1分以上")
        XCTAssertFalse(timer.soundEnabled)
        XCTAssertEqual(timer.folders.keys.sorted(), [NSHomeDirectory() + "/proj"], "~ 展開・末尾/除去・相対パスは捨てる")
        XCTAssertEqual(timer.unknownFields["future"], .number(1), "未知の項目は保持")

        let reencoded = try JSONDecoder().decode(LampConfig.self, from: JSONEncoder().encode(decoded)).sanitized()
        XCTAssertEqual(reencoded.responseTimer, timer)
    }

    func testBrokenTimerSectionDoesNotBreakOtherSettings() throws {
        let json = #"{"baseBrightness":12,"responseTimer":"oops"}"#
        let config = try JSONDecoder().decode(LampConfig.self, from: Data(json.utf8))
        XCTAssertEqual(config.baseBrightness, 12)
        XCTAssertEqual(config.responseTimer, ResponseTimerSettings())
    }

    // MARK: waits.json

    func testWaitsFileParsing() throws {
        let json = #"""
        {"version":1,"sessions":{
          "a":{"cwd":"/Users/x/proj","since":"2026-12-05T18:00:00+09:00"},
          "b":{"since":"2026-12-05T17:00:00+09:00"},
          "bad":{"cwd":"/x","since":"not a date"}}}
        """#
        let waits = try WaitsFileParser.parse(data: Data(json.utf8))
        XCTAssertEqual(waits.map(\.sessionID), ["b", "a"], "古い順・不正日付は除外")
        XCTAssertEqual(waits.first?.cwd, "/", "cwd なしは全体の既定扱い")
        XCTAssertThrowsError(try WaitsFileParser.parse(data: Data("{".utf8)))
        XCTAssertThrowsError(try WaitsFileParser.parse(data: Data(#"{"version":2,"sessions":{}}"#.utf8)))
    }

    // MARK: 期限・音

    func testExpiryAndLampEntries() {
        let tracker = ResponseTimerTracker()
        tracker.setWaits([ResponseWait(sessionID: "s", cwd: "/Users/x/proj", since: t0)])
        let settings = ResponseTimerSettings()

        let before = tracker.evaluate(now: t0.addingTimeInterval(49 * 60), settings: settings)
        XCTAssertEqual(before.count, 1)
        XCTAssertFalse(before[0].expired)
        XCTAssertEqual(before[0].remaining, 60, accuracy: 0.001)
        XCTAssertEqual(before[0].folderName, "proj")
        XCTAssertTrue(tracker.lampEntries(items: before, now: t0).isEmpty)

        let now = t0.addingTimeInterval(50 * 60)
        let after = tracker.evaluate(now: now, settings: settings)
        XCTAssertTrue(after[0].expired)
        let entries = tracker.lampEntries(items: after, now: now)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].state, .timerExpired)
        XCTAssertEqual(entries[0].channel, .timer)
    }

    func testFolderOffNeverExpires() {
        let tracker = ResponseTimerTracker()
        tracker.setWaits([ResponseWait(sessionID: "s", cwd: "/q", since: t0)])
        var settings = ResponseTimerSettings()
        settings.folders["/q"] = FolderTimerOverride(enabled: false)
        let items = tracker.evaluate(now: t0.addingTimeInterval(5 * 3600), settings: settings)
        XCTAssertNil(items[0].minutes)
        XCTAssertFalse(items[0].expired)
        XCTAssertFalse(tracker.shouldPlaySound(items: items, now: t0, settings: settings))
    }

    func testStaleWaitsAreIgnored() {
        let tracker = ResponseTimerTracker()
        tracker.setWaits([ResponseWait(sessionID: "s", cwd: "/", since: t0)])
        let items = tracker.evaluate(now: t0.addingTimeInterval(ResponseTimerTracker.staleLimit + 1), settings: ResponseTimerSettings())
        XCTAssertTrue(items.isEmpty)
    }

    func testSoundRepeatsAtIntervalUntilReply() {
        let tracker = ResponseTimerTracker()
        var settings = ResponseTimerSettings()
        settings.soundIntervalMinutes = 5
        tracker.setWaits([ResponseWait(sessionID: "s", cwd: "/", since: t0)])

        func sound(at minutes: Double) -> Bool {
            let now = t0.addingTimeInterval(minutes * 60)
            return tracker.shouldPlaySound(items: tracker.evaluate(now: now, settings: settings), now: now, settings: settings)
        }
        XCTAssertFalse(sound(at: 49))
        XCTAssertTrue(sound(at: 50), "期限切れの瞬間に鳴る")
        XCTAssertFalse(sound(at: 51))
        XCTAssertFalse(sound(at: 54.9))
        XCTAssertTrue(sound(at: 55), "間隔ごとに繰り返す")
        XCTAssertFalse(sound(at: 56))

        // 2 つ目のセッションが新たに期限切れ → 間隔を待たずに鳴る
        tracker.setWaits([ResponseWait(sessionID: "s", cwd: "/", since: t0),
                          ResponseWait(sessionID: "t", cwd: "/", since: t0.addingTimeInterval(7 * 60))])
        XCTAssertFalse(sound(at: 56.5))
        XCTAssertTrue(sound(at: 57))

        // 返答（waits から消える）で止まる
        tracker.setWaits([])
        XCTAssertFalse(sound(at: 70))
    }

    func testSoundOffStillShowsLamp() {
        let tracker = ResponseTimerTracker()
        var settings = ResponseTimerSettings()
        settings.soundEnabled = false
        tracker.setWaits([ResponseWait(sessionID: "s", cwd: "/", since: t0)])
        let now = t0.addingTimeInterval(3600)
        let items = tracker.evaluate(now: now, settings: settings)
        XCTAssertFalse(tracker.shouldPlaySound(items: items, now: now, settings: settings))
        XCTAssertEqual(tracker.lampEntries(items: items, now: now).count, 1)
    }

    func testDismissStopsLampAndSoundUntilNextStop() {
        let tracker = ResponseTimerTracker()
        let settings = ResponseTimerSettings()
        tracker.setWaits([ResponseWait(sessionID: "s", cwd: "/", since: t0)])
        let now = t0.addingTimeInterval(55 * 60)
        _ = tracker.shouldPlaySound(items: tracker.evaluate(now: now, settings: settings), now: now, settings: settings)

        tracker.dismiss(sessionID: "s")
        let later = now.addingTimeInterval(600)
        let items = tracker.evaluate(now: later, settings: settings)
        XCTAssertTrue(items[0].dismissed)
        XCTAssertTrue(tracker.lampEntries(items: items, now: later).isEmpty)
        XCTAssertFalse(tracker.shouldPlaySound(items: items, now: later, settings: settings))

        // 次の Stop（since が変わる）でまた通知対象に戻る
        let t1 = t0.addingTimeInterval(2 * 3600)
        tracker.setWaits([ResponseWait(sessionID: "s", cwd: "/", since: t1)])
        let again = tracker.evaluate(now: t1.addingTimeInterval(50 * 60), settings: settings)
        XCTAssertFalse(again[0].dismissed)
        XCTAssertTrue(again[0].expired)
    }

    // MARK: 状態機械・パターン

    func testTimerExpiredPriority() {
        let engine = LampEngine(clock: { self.t0 })
        _ = try? engine.postEvent(state: .waitingInput, source: "x", session: "in")
        let timerEntry = SessionEntry(sessionID: "s", state: .timerExpired, source: "proj",
                                      startedAt: t0, updatedAt: t0, expiresAt: t0.addingTimeInterval(3600), channel: .timer)
        engine.syncSessions([timerEntry], channel: .timer)
        XCTAssertEqual(engine.snapshot().state, .timerExpired, "入力待ちより上")

        _ = try? engine.postEvent(state: .waitingPermission, source: "x", session: "p")
        XCTAssertEqual(engine.snapshot().state, .waitingPermission, "同優先度では許可待ちが先")

        engine.clearSession("p")
        engine.syncSessions([], channel: .timer)
        XCTAssertEqual(engine.snapshot().state, .waitingInput, "タイマー解除で下位に戻る")
        XCTAssertEqual(engine.sessions.count, 1, "ソケット側のセッションには触れない")
    }

    func testTimerSyncDoesNotTouchFileChannel() {
        let engine = LampEngine(clock: { self.t0 })
        let fileEntry = SessionEntry(sessionID: "s", state: .idle, source: "claude-code",
                                     startedAt: t0, updatedAt: t0, expiresAt: t0.addingTimeInterval(60), channel: .file)
        engine.syncFileSessions([fileEntry])
        engine.syncSessions([], channel: .timer)
        XCTAssertEqual(engine.sessions.count, 1)
        engine.syncFileSessions([])
        XCTAssertEqual(engine.sessions.count, 0)
    }

    func testHeartbeatWaveformIsNewAndDistinct() {
        let config = PatternTable.default.timerExpired
        XCTAssertEqual(config.curve, .heartbeat)
        XCTAssertEqual(config.periodSec, 1.6)
        let p = 1.6
        XCTAssertEqual(config.waveform(elapsed: 0.0), 0, accuracy: 1e-9)
        XCTAssertEqual(config.waveform(elapsed: 0.08 * p), 1.0, accuracy: 1e-9, "1 拍目の頂点")
        XCTAssertEqual(config.waveform(elapsed: 0.19 * p), 0.0, accuracy: 1e-9, "拍の間は消灯")
        XCTAssertEqual(config.waveform(elapsed: 0.30 * p), 0.7, accuracy: 1e-9, "2 拍目は少し弱い")
        XCTAssertEqual(config.waveform(elapsed: 0.70 * p), 0.0, accuracy: 1e-9, "残りは休み")

        // 既存状態の既定は変わっていない
        let existing: [LampState] = [.waitingPermission, .waitingInput, .error, .finished, .idle, .base]
        for state in existing {
            XCTAssertNotEqual(PatternTable.default.config(for: state).curve, .heartbeat)
        }
        XCTAssertEqual(LampState.timerExpired.pattern, .heartbeat)
    }

    func testPatternsFileCanOverrideTimerExpired() throws {
        let json = #"{"version":1,"patterns":{"timer_expired":{"mode":"pulse","periodSec":2.0,"curve":"heartbeat"}}}"#
        let table = try PatternsFileParser.parse(data: Data(json.utf8))
        XCTAssertEqual(table.timerExpired.periodSec, 2.0)
        XCTAssertEqual(table.waitingInput, PatternTable.default.waitingInput)

        let none = try PatternsFileParser.parse(data: Data(#"{"version":1,"patterns":{}}"#.utf8))
        XCTAssertEqual(none.timerExpired, PatternTable.defaultTimerExpired)
    }

    // MARK: ウィジェット用スナップショット

    func testWidgetSnapshotSortsAndHidesOffSessions() throws {
        let tracker = ResponseTimerTracker()
        tracker.setWaits([
            ResponseWait(sessionID: "late", cwd: "/Users/x/late", since: t0.addingTimeInterval(600)),
            ResponseWait(sessionID: "early", cwd: "/Users/x/early", since: t0),
            ResponseWait(sessionID: "off", cwd: "/Users/x/off", since: t0),
        ])
        var settings = ResponseTimerSettings()
        settings.folders["/Users/x/off"] = FolderTimerOverride(enabled: false)
        let items = tracker.evaluate(now: t0, settings: settings)

        let snapshot = WidgetSnapshot.make(items: items, appRunning: true, now: t0)
        XCTAssertEqual(snapshot.items.map(\.folderName), ["early", "late"], "期限が近い順・OFF は載せない")
        XCTAssertFalse(String(data: try JSONEncoder().encode(snapshot), encoding: .utf8)!.contains("/Users/x"),
                       "フルパスは渡さない")

        let stopped = WidgetSnapshot.make(items: items, appRunning: false, now: t0)
        XCTAssertFalse(stopped.appRunning)
        XCTAssertTrue(stopped.items.isEmpty)

        let later = WidgetSnapshot.make(items: items, appRunning: true, now: t0.addingTimeInterval(30))
        XCTAssertTrue(snapshot.sameContent(as: later), "書き出し時刻だけの違いは同じ中身")
    }

    func testControllerPublishesWidgetOnlyWhenEnabledAndChanged() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioLampWidgetTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let waitsURL = dir.appendingPathComponent("waits.json")
        let widgetURL = dir.appendingPathComponent("group/widget.json")
        setenv("STUDIOLAMP_WAITS_FILE", waitsURL.path, 1)
        setenv("STUDIOLAMP_WIDGET_FILE", widgetURL.path, 1)
        defer { unsetenv("STUDIOLAMP_WAITS_FILE"); unsetenv("STUDIOLAMP_WIDGET_FILE") }

        let controller = LampController(configStore: ConfigStore(fileURL: dir.appendingPathComponent("config.json")),
                                        backend: MockLEDBackend())
        controller.playSound = { _ in }
        var reloads = 0
        controller.onWidgetSnapshotWritten = { reloads += 1 }

        let iso = ISO8601DateFormatter()
        try Data(#"{"version":1,"sessions":{"a":{"cwd":"/Users/x/proj","since":"\#(iso.string(from: Date()))"}}}"#.utf8)
            .write(to: waitsURL)
        controller.reloadWaitsFile()
        XCTAssertFalse(FileManager.default.fileExists(atPath: widgetURL.path), "既定では書かない")

        controller.widgetPublishingEnabled = true
        controller.updateResponseTimers(force: true)
        XCTAssertEqual(reloads, 1)
        let written = try JSONDecoder().decode(WidgetSnapshot.self, from: Data(contentsOf: widgetURL))
        XCTAssertEqual(written.items.map(\.folderName), ["proj"])
        XCTAssertTrue(written.appRunning)

        controller.updateResponseTimers(force: true)
        XCTAssertEqual(reloads, 1, "中身が同じなら再読み込みを頼まない")

        // 1 分たつと書き出し時刻だけ更新（生存通知）。再読み込みは頼まない。
        let before = written.generatedAt
        controller.publishWidgetSnapshot(items: controller.responseTimers, appRunning: true,
                                         now: Date().addingTimeInterval(LampController.widgetHeartbeatInterval + 1))
        let beat = try JSONDecoder().decode(WidgetSnapshot.self, from: Data(contentsOf: widgetURL))
        XCTAssertNotEqual(beat.generatedAt, before)
        XCTAssertEqual(beat.items, written.items)
        XCTAssertEqual(reloads, 1)

        controller.stop()
        let stopped = try JSONDecoder().decode(WidgetSnapshot.self, from: Data(contentsOf: widgetURL))
        XCTAssertFalse(stopped.appRunning, "終了時は停止中を書く")
        XCTAssertEqual(reloads, 2)
    }

    // MARK: コントローラー結合

    func testControllerWaitsFileLifecycle() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioLampTimerTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let waitsURL = dir.appendingPathComponent("waits.json")
        setenv("STUDIOLAMP_WAITS_FILE", waitsURL.path, 1)
        defer { unsetenv("STUDIOLAMP_WAITS_FILE") }

        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        let controller = LampController(configStore: store, backend: MockLEDBackend())
        var played: [String] = []
        controller.playSound = { played.append($0) }

        // 60 分前に Stop したセッション（既定 50 分 → 期限切れ）と、今 Stop したセッション
        let iso = ISO8601DateFormatter()
        let json = """
        {"version":1,"sessions":{
          "old":{"cwd":"/Users/x/proj","since":"\(iso.string(from: Date().addingTimeInterval(-3600)))"},
          "new":{"cwd":"/Users/x/other","since":"\(iso.string(from: Date()))"}}}
        """
        try Data(json.utf8).write(to: waitsURL)
        controller.reloadWaitsFile()

        XCTAssertEqual(controller.responseTimers.count, 2)
        XCTAssertEqual(controller.displayState, .timerExpired)
        XCTAssertEqual(played, ["Glass"])
        let status = controller.buildStatus()
        XCTAssertEqual(status.timers?.filter(\.expired).map(\.session), ["old"])

        // フォルダ設定で OFF → 期限切れが解除される（設定は一時ファイルへ保存）
        controller.updateTimerSettings { $0.folders["/Users/x/proj"] = FolderTimerOverride(enabled: false) }
        XCTAssertNotEqual(controller.displayState, .timerExpired)
        controller.updateTimerSettings { $0.folders = [:] }
        XCTAssertEqual(controller.displayState, .timerExpired)

        // 返答（フックが waits から消す）→ 解除
        try Data(#"{"version":1,"sessions":{}}"#.utf8).write(to: waitsURL)
        controller.reloadWaitsFile()
        XCTAssertTrue(controller.responseTimers.isEmpty)
        XCTAssertNotEqual(controller.displayState, .timerExpired)

        // 壊れたファイルは無視（直前の状態を維持）、ファイル削除は待ちなし
        try Data("{".utf8).write(to: waitsURL)
        controller.reloadWaitsFile()
        XCTAssertTrue(controller.responseTimers.isEmpty)
    }
}
