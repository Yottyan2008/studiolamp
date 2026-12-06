import XCTest
@testable import StudioLampCore

final class TestClock {
    var now: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.now = start
    }
    func advance(_ seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}

final class LampEngineTests: XCTestCase {
    private func makeEngine() -> (LampEngine, TestClock) {
        let clock = TestClock()
        let engine = LampEngine(clock: { clock.now })
        return (engine, clock)
    }

    // MARK: 優先度

    func testHigherPriorityWins() throws {
        let (engine, _) = makeEngine()
        try engine.postEvent(state: .waitingInput, source: "a", session: "s1")
        try engine.postEvent(state: .waitingPermission, source: "b", session: "s2")

        let snapshot = engine.snapshot()
        XCTAssertEqual(snapshot.state, .waitingPermission)
        XCTAssertEqual(snapshot.count, 1)
        XCTAssertEqual(snapshot.reason, "許可待ち・セッション1件")
    }

    func testFinishedIsBelowWaitingStates() throws {
        let (engine, _) = makeEngine()
        try engine.postEvent(state: .finished, source: "a", session: "s1")
        try engine.postEvent(state: .waitingInput, source: "b", session: "s2")
        XCTAssertEqual(engine.snapshot().state, .waitingInput)
    }

    func testFinishedIsAboveIdle() throws {
        let (engine, _) = makeEngine()
        try engine.postEvent(state: .idle, source: "a", session: "s1")
        try engine.postEvent(state: .finished, source: "b", session: "s2")
        XCTAssertEqual(engine.snapshot().state, .finished)
    }

    func testIdleIsAboveBase() throws {
        let (engine, _) = makeEngine()
        try engine.postEvent(state: .idle, source: "a", session: "s1")
        XCTAssertEqual(engine.snapshot().state, .idle)
        XCTAssertEqual(engine.snapshot().reason, "アイドル（放置）・セッション1件")
    }

    func testSamePriorityTieBreakWaitsForPermission() throws {
        let (engine, _) = makeEngine()
        try engine.postEvent(state: .error, source: "a", session: "s1")
        try engine.postEvent(state: .waitingPermission, source: "b", session: "s2")

        let snapshot = engine.snapshot()
        XCTAssertEqual(snapshot.state, .waitingPermission)
        XCTAssertEqual(snapshot.activePriority, 3)
    }

    // MARK: 集約

    func testSameStateCountsSessionsWithoutChangingPattern() throws {
        let (engine, _) = makeEngine()
        try engine.postEvent(state: .waitingPermission, source: "a", session: "s1")
        try engine.postEvent(state: .waitingPermission, source: "b", session: "s2")

        let snapshot = engine.snapshot()
        XCTAssertEqual(snapshot.state, .waitingPermission)
        XCTAssertEqual(snapshot.count, 2)
        XCTAssertEqual(snapshot.reason, "許可待ち・セッション2件")
        XCTAssertEqual(snapshot.state.pattern, .fastPulse)
    }

    func testDifferentPrioritySessionsAreListed() throws {
        let (engine, _) = makeEngine()
        try engine.postEvent(state: .waitingPermission, source: "a", session: "s1")
        try engine.postEvent(state: .waitingInput, source: "b", session: "s2")
        try engine.postEvent(state: .finished, source: "c", session: "s3")

        let snapshot = engine.snapshot()
        XCTAssertEqual(snapshot.sessions.count, 3)
        XCTAssertEqual(snapshot.sessions.first?.sessionID, "s1")
    }

    // MARK: TTL

    func testTTLExpiryFallsBackToBase() throws {
        let (engine, clock) = makeEngine()
        try engine.postEvent(state: .waitingPermission, source: "a", session: "s1", ttl: 5)
        XCTAssertEqual(engine.snapshot().state, .waitingPermission)

        clock.advance(6)
        XCTAssertEqual(engine.snapshot().state, .base)
        XCTAssertTrue(engine.sessions.isEmpty)
    }

    func testDefaultTTLValues() throws {
        let (engine, _) = makeEngine()
        let waiting = try engine.postEvent(state: .waitingPermission, source: "a", session: "s1")
        XCTAssertEqual(waiting.expiresAt.timeIntervalSince(waiting.updatedAt), 600, accuracy: 0.001)

        let error = try engine.postEvent(state: .error, source: "a", session: "s2")
        XCTAssertEqual(error.expiresAt.timeIntervalSince(error.updatedAt), 300, accuracy: 0.001)

        let input = try engine.postEvent(state: .waitingInput, source: "a", session: "s3")
        XCTAssertEqual(input.expiresAt.timeIntervalSince(input.updatedAt), 600, accuracy: 0.001)
    }

    func testExpiryOfHighestPriorityRevealsLowerOne() throws {
        let (engine, clock) = makeEngine()
        try engine.postEvent(state: .waitingPermission, source: "a", session: "s1", ttl: 5)
        try engine.postEvent(state: .waitingInput, source: "b", session: "s2", ttl: 600)

        XCTAssertEqual(engine.snapshot().state, .waitingPermission)
        clock.advance(10)
        XCTAssertEqual(engine.snapshot().state, .waitingInput)
    }

    // MARK: clear

    func testClearSession() throws {
        let (engine, _) = makeEngine()
        try engine.postEvent(state: .waitingPermission, source: "a", session: "s1")
        XCTAssertTrue(engine.clearSession("s1"))
        XCTAssertFalse(engine.clearSession("s1"))
        XCTAssertEqual(engine.snapshot().state, .base)
        XCTAssertEqual(engine.history.first?.action, .clear)
    }

    func testClearOneOfTwoKeepsCount() throws {
        let (engine, _) = makeEngine()
        try engine.postEvent(state: .waitingPermission, source: "a", session: "s1")
        try engine.postEvent(state: .waitingPermission, source: "b", session: "s2")
        engine.clearSession("s1")
        let snapshot = engine.snapshot()
        XCTAssertEqual(snapshot.state, .waitingPermission)
        XCTAssertEqual(snapshot.count, 1)
    }

    // MARK: finished

    func testFinishedIsTemporary() throws {
        let (engine, clock) = makeEngine()
        try engine.postEvent(state: .finished, source: "a", session: "s1")
        XCTAssertEqual(engine.snapshot().state, .finished)

        clock.advance(31)
        XCTAssertEqual(engine.snapshot().state, .base)
    }

    func testFinishedTTLIsCappedAt30Seconds() throws {
        let (engine, _) = makeEngine()
        let entry = try engine.postEvent(state: .finished, source: "a", session: "s1", ttl: 600)
        XCTAssertEqual(entry.expiresAt.timeIntervalSince(entry.updatedAt), 30, accuracy: 0.001)
    }

    // MARK: 入力検証

    func testBaseStateIsRejected() {
        let (engine, _) = makeEngine()
        XCTAssertThrowsError(try engine.postEvent(state: .base, source: "a", session: "s1"))
    }

    func testInvalidTTLIsRejected() {
        let (engine, _) = makeEngine()
        XCTAssertThrowsError(try engine.postEvent(state: .waitingInput, source: "a", session: "s1", ttl: 0))
        XCTAssertThrowsError(try engine.postEvent(state: .waitingInput, source: "a", session: "s1", ttl: -1))
    }

    func testLongTTLIsClampedToOneHour() throws {
        let (engine, _) = makeEngine()
        let entry = try engine.postEvent(state: .error, source: "a", session: "s1", ttl: 99999)
        XCTAssertEqual(entry.expiresAt.timeIntervalSince(entry.updatedAt), 3600, accuracy: 0.001)
    }

    // MARK: 履歴

    func testHistoryKeepsOnlyLastTen() throws {
        let (engine, clock) = makeEngine()
        for index in 0..<15 {
            try engine.postEvent(state: .waitingInput, source: "a", session: "s\(index)")
            clock.advance(1)
        }
        XCTAssertEqual(engine.history.count, 10)
        XCTAssertEqual(engine.history.first?.session, "s14")
    }

    // MARK: パターン

    func testPatternBrightnessIsWithinBounds() {
        for pattern in [LampPattern.steady, .fastPulse, .slowPulse, .tripleBlink, .doubleBlink] {
            for step in 0...200 {
                let elapsed = Double(step) * 0.05
                let value = LampPatterns.brightness(pattern: pattern, elapsed: elapsed, base: 0.7)
                XCTAssertGreaterThanOrEqual(value, 0.0, "\(pattern) at \(elapsed)")
                XCTAssertLessThanOrEqual(value, 1.0, "\(pattern) at \(elapsed)")
            }
        }
    }

    func testSteadyUsesBaseBrightness() {
        XCTAssertEqual(LampPatterns.brightness(pattern: .steady, elapsed: 3, base: 0.4), 0.4, accuracy: 0.0001)
    }

    func testDoubleBlinkReturnsToBase() {
        // フェーズB: 波形 × 基本輝度。点灯時は base(0.3)、消灯時は 0、点滅終了後も base(0.3)
        XCTAssertEqual(LampPatterns.brightness(pattern: .doubleBlink, elapsed: 0, base: 0.3), 0.3, accuracy: 0.0001)
        XCTAssertEqual(LampPatterns.brightness(pattern: .doubleBlink, elapsed: 0.17, base: 0.3), 0.0, accuracy: 0.0001)
        XCTAssertEqual(LampPatterns.brightness(pattern: .doubleBlink, elapsed: 1.0, base: 0.3), 0.3, accuracy: 0.0001)
    }

    func testTripleBlinkGoesDark() {
        // 1.2 秒以降は休み（消灯）なので 0。
        XCTAssertEqual(LampPatterns.brightness(pattern: .tripleBlink, elapsed: 1.3, base: 0.5), 0.0, accuracy: 0.0001)
    }

    // MARK: 設定

    func testConfigSanitization() {
        var config = LampConfig(baseBrightness: 999, representativeTemperature: "nonsense")
        config = config.sanitized()
        XCTAssertEqual(config.baseBrightness, 255)
        XCTAssertEqual(config.representativeTemperature, "cpuMax")

        var low = LampConfig(baseBrightness: -20)
        low = low.sanitized()
        XCTAssertEqual(low.baseBrightness, 0)
    }

    func testTouchSettingsDefaultsAndSanitization() {
        let settings = TouchSettings(scrollVariant: "invalid", momentumTau: -1).sanitized()
        XCTAssertTrue(settings.enabled)
        XCTAssertEqual(settings.scrollVariant, "continuous")
        XCTAssertTrue(settings.scrollMomentum)
        XCTAssertEqual(settings.momentumTau, 0.30)
    }

    func testConfigPreservesUnknownFieldsWithTouchNamespace() throws {
        let data = Data(#"{"baseBrightness":123,"representativeTemperature":"gpuMax","future":42,"touch":{"scrollVariant":"classic","futureTouch":{"enabled":true}}}"#.utf8)
        let decoded = try JSONDecoder().decode(LampConfig.self, from: data)
        let roundTrip = try JSONEncoder().encode(decoded)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: roundTrip) as? [String: Any])
        XCTAssertEqual(object["future"] as? Int, 42)
        let touch = try XCTUnwrap(object["touch"] as? [String: Any])
        XCTAssertEqual(touch["futureTouch"] as? [String: Bool], ["enabled": true])
        XCTAssertEqual(touch["scrollVariant"] as? String, "classic")
    }

    func testConfigAcceptsSSDRepresentative() {
        let config = LampConfig(representativeTemperature: "ssdMax").sanitized()
        XCTAssertEqual(config.representativeTemperature, "ssdMax")
        XCTAssertTrue(LampConfig.allowedRepresentatives.contains("ssdMax"))
    }

    func testRepresentativeModeSelectsSensor() {
        let snapshot = SensorSnapshot(cpu: 50, gpu: 60, soc: 55, ssd: 30)
        XCTAssertEqual(snapshot.representative("cpuMax"), 50)
        XCTAssertEqual(snapshot.representative("gpuMax"), 60)
        XCTAssertEqual(snapshot.representative("socMax"), 55)
        XCTAssertEqual(snapshot.representative("ssdMax"), 30)
        // 既存の「最大」は CPU/GPU/SoC のみを対象にする（SSD は含めない）。
        XCTAssertEqual(snapshot.representative("hottest"), 60)
        XCTAssertEqual(snapshot.representative("nonsense"), 50)

        // SSD センサーが読めないときは nil（メニューバーは「SSD —」になる）。
        let missingSSD = SensorSnapshot(cpu: 50, gpu: 60, soc: 55)
        XCTAssertNil(missingSSD.representative("ssdMax"))
    }

    func testConfigStoreRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioLampTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: url)
        store.update { $0.baseBrightness = 123; $0.representativeTemperature = "gpuMax" }

        // 保存は非同期なので、読み直しは少し待つ。
        let deadline = Date().addingTimeInterval(2)
        var loaded: LampConfig?
        while Date() < deadline {
            if let data = try? Data(contentsOf: url),
               let value = try? JSONDecoder().decode(LampConfig.self, from: data),
               value.baseBrightness == 123 {
                loaded = value
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(loaded?.baseBrightness, 123)
        XCTAssertEqual(loaded?.representativeTemperature, "gpuMax")
    }

    // MARK: プロトコル

    func testProtocolRoundTrip() throws {
        let request = LampRequest(cmd: "event", state: "waiting_permission", source: "claude-code", session: "abc", ttl: 600)
        let line = try LampProtocol.encodeLine(request)
        let decoded = try LampProtocol.decodeRequest(line)
        XCTAssertEqual(decoded, request)

        let response = LampResponse(ok: true, message: "ok")
        let responseLine = try LampProtocol.encodeLine(response)
        let decodedResponse = try LampProtocol.decodeLine(responseLine)
        XCTAssertEqual(decodedResponse, response)
    }

    func testSocketRoundTrip() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("lamp-test-\(UUID().uuidString).sock").path
        let server = EventServer(path: path) { request in
            LampResponse(ok: true, message: "echo:\(request.cmd)")
        }
        defer { server.stop() }
        try server.start()

        var response: LampResponse?
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if let value = try? SocketClient.send(LampRequest(cmd: "ping"), path: path) {
                response = value
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(response?.ok, true)
        XCTAssertEqual(response?.message, "echo:ping")
    }
}
