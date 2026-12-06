import XCTest
@testable import StudioLampCore

final class PhaseBTests: XCTestCase {

    // MARK: - 1. パターン連動：波形×基本輝度の計算（基本 0／50%／100%）

    func testPatternBrightnessScalingAtZero() {
        let base = 0.0
        let patterns: [LampPattern] = [.steady, .fastPulse, .slowPulse, .tripleBlink, .doubleBlink]

        for pattern in patterns {
            for step in 0...50 {
                let elapsed = Double(step) * 0.1
                let brightness = LampPatterns.brightness(pattern: pattern, elapsed: elapsed, base: base)
                XCTAssertEqual(brightness, 0.0, accuracy: 0.0001,
                               "基本輝度 0 のときは \(pattern) は常時消灯 (elapsed=\(elapsed))")
            }
        }
    }

    func testPatternBrightnessScalingAtFiftyPercent() {
        let base = 0.5

        // steady は常に base (0.5)
        XCTAssertEqual(LampPatterns.brightness(pattern: .steady, elapsed: 0.0, base: base), 0.5, accuracy: 0.0001)
        XCTAssertEqual(LampPatterns.brightness(pattern: .steady, elapsed: 1.0, base: base), 0.5, accuracy: 0.0001)

        // fastPulse は周期 1.0s。t=0.5 で山 (波形 1.0 -> 0.5)、t=0.0 で谷 (波形 0.0 -> 0.0)
        let fastPeak = LampPatterns.brightness(pattern: .fastPulse, elapsed: 0.5, base: base)
        let fastTrough = LampPatterns.brightness(pattern: .fastPulse, elapsed: 0.0, base: base)
        XCTAssertEqual(fastPeak, 0.5, accuracy: 0.0001)
        XCTAssertEqual(fastTrough, 0.0, accuracy: 0.0001)

        // tripleBlink は点灯時 0.5、消灯時 0.0
        let tripleOn = LampPatterns.brightness(pattern: .tripleBlink, elapsed: 0.05, base: base)
        let tripleOff = LampPatterns.brightness(pattern: .tripleBlink, elapsed: 0.20, base: base)
        XCTAssertEqual(tripleOn, 0.5, accuracy: 0.0001)
        XCTAssertEqual(tripleOff, 0.0, accuracy: 0.0001)

        // doubleBlink は点灯時 0.5、消灯時 0.0、終了後 0.5
        let doubleOn = LampPatterns.brightness(pattern: .doubleBlink, elapsed: 0.05, base: base)
        let doubleOff = LampPatterns.brightness(pattern: .doubleBlink, elapsed: 0.17, base: base)
        let doubleAfter = LampPatterns.brightness(pattern: .doubleBlink, elapsed: 1.0, base: base)
        XCTAssertEqual(doubleOn, 0.5, accuracy: 0.0001)
        XCTAssertEqual(doubleOff, 0.0, accuracy: 0.0001)
        XCTAssertEqual(doubleAfter, 0.5, accuracy: 0.0001)
    }

    func testPatternBrightnessScalingAtHundredPercent() {
        let base = 1.0

        // steady は 1.0
        XCTAssertEqual(LampPatterns.brightness(pattern: .steady, elapsed: 0.0, base: base), 1.0, accuracy: 0.0001)

        // 各パターンの最大値は 1.0 を超えない
        for pattern in [LampPattern.steady, .fastPulse, .slowPulse, .tripleBlink, .doubleBlink] {
            for step in 0...50 {
                let elapsed = Double(step) * 0.1
                let brightness = LampPatterns.brightness(pattern: pattern, elapsed: elapsed, base: base)
                XCTAssertGreaterThanOrEqual(brightness, 0.0)
                XCTAssertLessThanOrEqual(brightness, 1.0)
            }
        }
    }

    func testPatternBrightnessClamping() {
        // 負の基本輝度は 0 にクランプ
        XCTAssertEqual(LampPatterns.brightness(pattern: .steady, elapsed: 0, base: -0.5), 0.0, accuracy: 0.0001)
        // 1.0 を超える基本輝度は 1.0 にクランプ
        XCTAssertEqual(LampPatterns.brightness(pattern: .steady, elapsed: 0, base: 1.5), 1.0, accuracy: 0.0001)
    }

    // MARK: - 2. アプリのフォールバック：ヘルパー不在時に mock で起動し続ける

    func testRealBackendFallbackToMockWhenHelperMissing() {
        let nonExistentSocket = "/tmp/studiolamp-test-missing-\(UUID().uuidString).sock"
        let backend = RealLEDBackend(socketPath: nonExistentSocket)

        // 初期状態は mock フォールバック
        XCTAssertEqual(backend.name, "mock")
        XCTAssertNotNil(backend.note)
        XCTAssertTrue(backend.note?.contains("モック") == true)

        // begin を呼んでもクラッシュしない
        backend.begin(baseBrightness: 0.5)
        XCTAssertEqual(backend.name, "mock")

        // apply を呼ぶと fallback (MockLEDBackend) に渡される
        let frame = LampFrame(brightness: 0.75, state: .waitingPermission, pattern: .fastPulse)
        backend.apply(frame)

        XCTAssertEqual(backend.displayBrightness, 0.75)

        // shutdown も安全に呼べる
        backend.shutdown()
        XCTAssertEqual(backend.displayBrightness, 0.0)
    }

    func testLampControllerFallbackIntegration() {
        let nonExistentSocket = "/tmp/studiolamp-test-ctrl-\(UUID().uuidString).sock"
        let backend = RealLEDBackend(socketPath: nonExistentSocket)
        let controller = LampController(backend: backend)

        controller.start()
        defer { controller.stop() }

        // ヘルパー不在でも正常に起動し、backendName は mock
        XCTAssertEqual(controller.backendName, "mock")
        XCTAssertTrue(controller.backendNote?.contains("モック") == true)

        // イベントを受付・処理できる
        let response = controller.handle(LampRequest(
            cmd: "event",
            state: "waiting_permission",
            source: "test",
            session: "test-sess",
            ttl: 60
        ))
        XCTAssertTrue(response.ok)
        XCTAssertEqual(controller.displayState, .waitingPermission)
    }

    // MARK: - 3. ヘルパープロトコル：--mock モードでの単体検証

    private func findHelperBinary() -> String? {
        let current = FileManager.default.currentDirectoryPath
        let candidates = [
            current + "/.build/debug/studiolamp-helper",
            current + "/.build/arm64-apple-macosx/debug/studiolamp-helper",
            current + "/bin/studiolamp-helper",
            Bundle(for: PhaseBTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("studiolamp-helper").path,
            Bundle(for: PhaseBTests.self).bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("studiolamp-helper").path
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func testHelperProtocolMockValidation() throws {
        guard let helperBinary = findHelperBinary() else {
            XCTFail("studiolamp-helper バイナリが見つかりません。先に swift build してください。")
            return
        }

        // Unix ドメインソケットは 104 文字制限があるため /tmp 直下に短い名前で作る
        let shortID = UUID().uuidString.prefix(8)
        let tempDir = URL(fileURLWithPath: "/tmp/sl-\(shortID)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let socketPath = tempDir.appendingPathComponent("h.sock").path
        let recordPath = tempDir.appendingPathComponent("r.log").path

        // ヘルパープロセスを --mock で起動
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helperBinary)
        process.arguments = [
            "--socket", socketPath,
            "--mock", recordPath
        ]
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice

        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        // ソケットが生成されるまで待機（最大2秒）
        let deadline = Date().addingTimeInterval(2.0)
        var connected = false
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: socketPath) {
                // 接続を試行
                if let testConn = HelperConnection(path: socketPath) {
                    testConn.close()
                    connected = true
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(connected, "ヘルパーがソケットを作成して接続可能になること")

        // HelperConnection でコマンド送信
        guard let connection = HelperConnection(path: socketPath) else {
            XCTFail("HelperConnection の初期化に失敗")
            return
        }
        defer { connection.close() }

        // 1. ping -> pong
        let pingResp = try connection.send(.ping)
        XCTAssertTrue(pingResp.ok)
        XCTAssertEqual(pingResp.message, "pong")

        // 2. set_brightness 32768
        let brightResp = try connection.send(.setBrightness(32768))
        XCTAssertTrue(brightResp.ok)

        // 3. power true / false
        let powerOnResp = try connection.send(.power(true))
        XCTAssertTrue(powerOnResp.ok)
        let powerOffResp = try connection.send(.power(false))
        XCTAssertTrue(powerOffResp.ok)

        // 4. restore
        let restoreResp = try connection.send(.restore)
        XCTAssertTrue(restoreResp.ok)

        // ヘルパーは直列にクライアントを処理するため、次の接続へ行く前に connection を閉じる
        connection.close()

        // 5. 不正なコマンドの拒否（生のソケットで不正 JSON を送る）
        let rawFD = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(rawFD, 0)
        defer { Darwin.close(rawFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() { buf[i] = b }
        }
        let connectRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(rawFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(connectRes, 0)

        // 不正コマンド 1: 未知の cmd
        let badCmdJSON = "{\"cmd\":\"dangerous_write\",\"key\":\"F0Tg\"}\n"
        write(rawFD, badCmdJSON, badCmdJSON.utf8.count)
        var readBuf = [UInt8](repeating: 0, count: 1024)
        var n = read(rawFD, &readBuf, readBuf.count)
        XCTAssertGreaterThan(n, 0)
        let badCmdResp = String(bytes: readBuf.prefix(n), encoding: .utf8) ?? ""
        XCTAssertTrue(badCmdResp.contains("\"ok\":false"), "未知の cmd は拒否されること: \(badCmdResp)")

        // 不正コマンド 2: 範囲外の輝度 (70000)
        let badValueJSON = "{\"cmd\":\"set_brightness\",\"value\":70000}\n"
        write(rawFD, badValueJSON, badValueJSON.utf8.count)
        n = read(rawFD, &readBuf, readBuf.count)
        XCTAssertGreaterThan(n, 0)
        let badValResp = String(bytes: readBuf.prefix(n), encoding: .utf8) ?? ""
        XCTAssertTrue(badValResp.contains("\"ok\":false"), "範囲外の輝度は拒否されること: \(badValResp)")

        Darwin.close(rawFD)

        // 6. ヘルパー終了時の restore 動作
        connection.close()
        process.terminate() // SIGTERM
        process.waitUntilExit()

        // ソケットがクリーンアップされていること
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath), "ヘルパー終了後にソケットが削除されていること")

        // 記録ファイルの内容を検証
        let recordData = try Data(contentsOf: URL(fileURLWithPath: recordPath))
        let recordString = String(data: recordData, encoding: .utf8) ?? ""
        let lines = recordString.split(separator: "\n").map(String.init).filter { !$0.isEmpty }

        // 記録されたコマンドの JSON をパースして期待通りか確認
        // 期待される順序:
        // 1. set_brightness 32768
        // 2. power true
        // 3. power false
        // 4. restore
        // 5. 終了時 restore
        XCTAssertEqual(lines.count, 5, "期待された5件のレコードが記録されていること: \(lines)")

        guard lines.count >= 5 else { return }

        // 1: set_brightness
        let obj1 = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        XCTAssertEqual(obj1?["cmd"] as? String, "set_brightness")
        XCTAssertEqual(obj1?["value"] as? Int, 32768)

        // 2: power true
        let obj2 = try JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any]
        XCTAssertEqual(obj2?["cmd"] as? String, "power")
        XCTAssertEqual(obj2?["on"] as? Bool, true)

        // 3: power false
        let obj3 = try JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String: Any]
        XCTAssertEqual(obj3?["cmd"] as? String, "power")
        XCTAssertEqual(obj3?["on"] as? Bool, false)

        // 4: restore
        let obj4 = try JSONSerialization.jsonObject(with: Data(lines[3].utf8)) as? [String: Any]
        XCTAssertEqual(obj4?["cmd"] as? String, "restore")
        XCTAssertEqual(obj4?["brightness"] as? Int, 65535)
        XCTAssertEqual(obj4?["power"] as? Bool, true)

        // 5: 終了時 restore
        let obj5 = try JSONSerialization.jsonObject(with: Data(lines[4].utf8)) as? [String: Any]
        XCTAssertEqual(obj5?["cmd"] as? String, "restore")
        XCTAssertEqual(obj5?["brightness"] as? Int, 65535)
        XCTAssertEqual(obj5?["power"] as? Bool, true)
    }

    // MARK: - 4. 実機バックエンドと --mock ヘルパーの結合動作

    func testRealBackendConnectedToMockHelper() throws {
        guard let helperBinary = findHelperBinary() else {
            XCTFail("studiolamp-helper バイナリが見つかりません。先に swift build してください。")
            return
        }

        // Unix ドメインソケットは 104 文字制限があるため /tmp 直下に短い名前で作る
        let shortID = UUID().uuidString.prefix(8)
        let tempDir = URL(fileURLWithPath: "/tmp/sl-\(shortID)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let socketPath = tempDir.appendingPathComponent("h.sock").path
        let recordPath = tempDir.appendingPathComponent("r.log").path

        let process = Process()
        process.executableURL = URL(fileURLWithPath: helperBinary)
        process.arguments = ["--socket", socketPath, "--mock", recordPath]
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        // ソケット待機
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: socketPath),
               let c = HelperConnection(path: socketPath) {
                c.close()
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        let backend = RealLEDBackend(socketPath: socketPath)
        // begin で接続が確立され、power(true) と setBrightness が送られる
        backend.begin(baseBrightness: 0.5)

        XCTAssertEqual(backend.name, "real")
        XCTAssertTrue(backend.note?.contains("実機") == true)
        XCTAssertNil(backend.displayBrightness, "実機接続時は displayBrightness は nil")

        // フレームを適用 (0.8 -> scaled 52428)
        let frame = LampFrame(brightness: 0.8, state: .waitingPermission, pattern: .fastPulse)
        backend.apply(frame)

        // 終了
        backend.shutdown()

        // 記録ファイルを確認
        let recordData = try Data(contentsOf: URL(fileURLWithPath: recordPath))
        let recordString = String(data: recordData, encoding: .utf8) ?? ""
        let lines = recordString.split(separator: "\n").map(String.init).filter { !$0.isEmpty }

        // begin: power(true), set_brightness(32768)
        // apply: set_brightness(52428)
        // shutdown: restore
        XCTAssertGreaterThanOrEqual(lines.count, 4)

        let cmds = lines.compactMap { line -> String? in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return nil }
            return obj["cmd"] as? String
        }
        XCTAssertTrue(cmds.contains("power"))
        XCTAssertTrue(cmds.contains("set_brightness"))
        XCTAssertTrue(cmds.contains("restore"))
    }
}
