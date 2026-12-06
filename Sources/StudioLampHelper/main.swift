import Foundation
import IOKit
import CoreFoundation
import Dispatch

// MARK: - StudioLamp 特権ヘルパー
//
// root の LaunchDaemon として動き、Unix ソケット上の 1 行 JSON だけを受ける。
// SMC へ書けるのは `LSLB`（輝度）と `LSOO`（オン／オフ）の 2 キーだけ。
// これ以外のキー名・コマンド・フィールドはすべて拒否する。
//
// `--mock <path>` で SMC に触らず、受け取った値をファイルへ記録するモードになる
// （単体検証用。実際の書き込みは行わない）。

// MARK: - ログ

private let logFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter
}()

private func log(_ message: String) {
    let line = "\(logFormatter.string(from: Date())) studiolamp-helper: \(message)\n"
    // FileHandle.write(_:) は書き込み失敗（ディスク満杯など）で NSException を投げて
    // プロセスごと落ちる。ログは失っても本体は止めないよう、write(2) で直接書いて結果は捨てる。
    let bytes = Array(line.utf8)
    bytes.withUnsafeBytes { pointer in
        _ = Darwin.write(STDERR_FILENO, pointer.baseAddress, pointer.count)
    }
}

// MARK: - 設定

private struct Options {
    var socketPath = "/var/run/studiolamp-helper.sock"
    var mockRecordPath: String?
    var groupName: String?
    var idleTimeout: TimeInterval = 600
}

private func usage() -> String {
    """
    usage: studiolamp-helper [options]
      --socket <path>         Unix ソケットのパス（既定 /var/run/studiolamp-helper.sock）
      --group <name|gid>      ソケットのグループ（既定 0600。指定時は root:<group> 0660）
      --idle-timeout <秒>     無通信で restore するまでの秒数（既定 600）
      --mock <path>           SMC に書かず、受け取った値列をファイルへ記録する
    """
}

private func parseOptions() throws -> Options {
    var options = Options()
    let args = CommandLine.arguments
    var index = 1
    while index < args.count {
        let arg = args[index]
        switch arg {
        case "--socket":
            index += 1
            guard index < args.count else { throw HelperStartupError.badArgument("--socket に値がありません") }
            options.socketPath = args[index]
        case "--group":
            index += 1
            guard index < args.count else { throw HelperStartupError.badArgument("--group に値がありません") }
            options.groupName = args[index]
        case "--idle-timeout":
            index += 1
            guard index < args.count, let value = TimeInterval(args[index]), value > 0 else {
                throw HelperStartupError.badArgument("--idle-timeout は正の秒数で指定してください")
            }
            options.idleTimeout = value
        case "--mock":
            index += 1
            guard index < args.count else { throw HelperStartupError.badArgument("--mock にパスがありません") }
            options.mockRecordPath = args[index]
        case "--help", "-h":
            print(usage())
            exit(0)
        default:
            throw HelperStartupError.badArgument("未知の引数です: \(arg)")
        }
        index += 1
    }
    return options
}

private enum HelperStartupError: Error, CustomStringConvertible {
    case badArgument(String)
    case mockFileFailed(String)
    case smcUnavailable
    case socketFailed(String)
    case groupFailed(String)

    var description: String {
        switch self {
        case .badArgument(let message): return message
        case .mockFileFailed(let path): return "記録ファイルを開けません: \(path)"
        case .smcUnavailable: return "AppleSMC を開けません（root で実行していますか）"
        case .socketFailed(let message): return "ソケットを用意できません: \(message)"
        case .groupFailed(let message): return "グループを解決できません: \(message)"
        }
    }
}

// MARK: - SMC 書き込み層（差し替え式）

private protocol LEDWriter: AnyObject {
    func setBrightness(_ value: UInt16) throws
    func setPower(on: Bool) throws
    func restore() throws
}

private extension LEDWriter {
    /// `LSLB=65535` に戻し、`LSOO` をオン側へ。
    func restore() throws {
        try setBrightness(65535)
        try setPower(on: true)
    }
}

// MARK: - モック書き込み層

private final class MockLEDWriter: LEDWriter {
    private let handle: FileHandle
    private let path: String

    init?(recordPath: String) {
        self.path = recordPath
        let url = URL(fileURLWithPath: recordPath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: recordPath, contents: nil) else { return nil }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        self.handle = handle
    }

    deinit {
        try? handle.close()
    }

    func setBrightness(_ value: UInt16) throws {
        try record(["cmd": "set_brightness", "value": Int(value)])
    }

    func setPower(on: Bool) throws {
        try record(["cmd": "power", "on": on])
    }

    func restore() throws {
        try record(["cmd": "restore", "brightness": 65535, "power": true])
    }

    private func record(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        var line = data
        line.append(0x0A)
        try handle.write(contentsOf: line)
        try handle.synchronize()
    }
}

// MARK: - 実 SMC 書き込み層

private enum SMCWriteError: Error, CustomStringConvertible {
    case serviceNotFound
    case callFailed(kern_return_t)
    case shortReply
    case resultCode(UInt8, String)
    case keyRejected(String)
    case keyInfoFailed(String)
    case sizeMismatch(String, expected: Int, actual: Int)

    var description: String {
        switch self {
        case .serviceNotFound: return "AppleSMC が見つからない"
        case .callFailed(let kr): return "AppleSMC 呼び出し失敗 (kr=0x\(String(kr, radix: 16)))"
        case .shortReply: return "AppleSMC の応答が短い"
        case .resultCode(let code, let key): return "\(key) の書き込み結果コード \(code)"
        case .keyRejected(let key): return "\(key) への書き込みは許可されていない"
        case .keyInfoFailed(let key): return "\(key) のキー情報を取得できない"
        case .sizeMismatch(let key, let expected, let actual):
            return "\(key) のサイズが想定と違う (expected \(expected), actual \(actual))"
        }
    }
}

/// SMC への書き込みはこのクラスだけが持つ。キーは LSLB / LSOO に固定。
private final class SMCLEDWriter: LEDWriter {
    private static let structSize = 80
    private static let brightnessKey = "LSLB"
    private static let powerKey = "LSOO"

    private enum Offset {
        static let key = 0
        static let keyInfoDataSize = 28
        static let keyInfoDataType = 32
        static let result = 40
        static let data8 = 42
        static let bytes = 48
    }

    private enum Command {
        static let kernelIndex: UInt32 = 2
        static let writeBytes: UInt8 = 6
        static let readKeyInfo: UInt8 = 9
    }

    private var connection: io_connect_t = 0
    private let lock = NSLock()

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        guard kr == kIOReturnSuccess else { return nil }
        connection = conn
    }

    deinit {
        if connection != 0 {
            IOServiceClose(connection)
            connection = 0
        }
    }

    func setBrightness(_ value: UInt16) throws {
        // ui16 はビッグエンディアン。
        let bytes = [UInt8(value >> 8), UInt8(value & 0xff)]
        try write(key: Self.brightnessKey, bytes: bytes, fallback: (2, "ui16"))
    }

    func setPower(on: Bool) throws {
        try write(key: Self.powerKey, bytes: [on ? 1 : 0], fallback: (1, "flag"))
    }

    // MARK: 内部

    private func write(key: String,
                       bytes: [UInt8],
                       fallback: (size: UInt32, type: String)) throws {
        // 二重の固定。呼び出し元が増えてもこの 2 キー以外は通らない。
        guard key == Self.brightnessKey || key == Self.powerKey else {
            throw SMCWriteError.keyRejected(key)
        }
        guard connection != 0 else { throw SMCWriteError.serviceNotFound }

        lock.lock()
        defer { lock.unlock() }

        let info: (size: UInt32, type: String)
        if let queried = try? keyInfo(key) {
            info = queried
        } else {
            // LSOO は書き込み専用だが KEYINFO は読める想定。万一読めない場合だけ
            // 実機調査で確定した属性を使う（この 2 キーに限る）。
            log("\(key): キー情報を読めないため既知の属性を使用 size=\(fallback.size) type=\(fallback.type)")
            info = fallback
        }
        guard Int(info.size) == bytes.count else {
            throw SMCWriteError.sizeMismatch(key, expected: bytes.count, actual: Int(info.size))
        }

        var input = makeInput(key: key, command: Command.writeBytes, keyInfo: info, bytes: bytes)
        let output = try call(input: &input)
        let result = output[Offset.result]
        guard result == 0 else { throw SMCWriteError.resultCode(result, key) }
    }

    private func keyInfo(_ key: String) throws -> (size: UInt32, type: String) {
        var input = makeInput(key: key, command: Command.readKeyInfo, keyInfo: nil, bytes: [])
        let output = try call(input: &input)
        guard output[Offset.result] == 0 else { throw SMCWriteError.keyInfoFailed(key) }

        let size = UInt32(output[Offset.keyInfoDataSize])
            | (UInt32(output[Offset.keyInfoDataSize + 1]) << 8)
            | (UInt32(output[Offset.keyInfoDataSize + 2]) << 16)
            | (UInt32(output[Offset.keyInfoDataSize + 3]) << 24)
        let type = dataTypeString(from: output)
        guard size > 0, size <= 32 else { throw SMCWriteError.keyInfoFailed(key) }
        return (size, type)
    }

    private func dataTypeString(from output: [UInt8]) -> String {
        let b = output[Offset.keyInfoDataType..<(Offset.keyInfoDataType + 4)]
        let value = UInt32(b[b.startIndex])
            | (UInt32(b[b.startIndex + 1]) << 8)
            | (UInt32(b[b.startIndex + 2]) << 16)
            | (UInt32(b[b.startIndex + 3]) << 24)
        let chars = (0..<4).map { i -> Character in
            let scalar = UnicodeScalar((value >> (8 * UInt32(3 - i))) & 0xff) ?? " "
            return Character(scalar)
        }
        return String(chars)
    }

    private func makeInput(key: String,
                           command: UInt8,
                           keyInfo: (size: UInt32, type: String)?,
                           bytes: [UInt8]) -> [UInt8] {
        var input = [UInt8](repeating: 0, count: Self.structSize)
        let chars = Array(key.utf8)
        guard chars.count == 4 else { return input }
        let value = (UInt32(chars[0]) << 24) | (UInt32(chars[1]) << 16)
            | (UInt32(chars[2]) << 8) | UInt32(chars[3])
        for i in 0..<4 {
            input[Offset.key + i] = UInt8((value >> (8 * UInt32(i))) & 0xff)
        }

        if let info = keyInfo {
            for i in 0..<4 {
                input[Offset.keyInfoDataSize + i] = UInt8((info.size >> (8 * UInt32(i))) & 0xff)
            }
            let typeBytes = Array(info.type.utf8)
            for i in 0..<min(4, typeBytes.count) {
                input[Offset.keyInfoDataType + i] = typeBytes[i]
            }
        }

        input[Offset.data8] = command
        for (i, byte) in bytes.prefix(32).enumerated() {
            input[Offset.bytes + i] = byte
        }
        return input
    }

    private func call(input: inout [UInt8]) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: Self.structSize)
        var outputSize = Self.structSize
        let kr: kern_return_t = input.withUnsafeBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr in
                IOConnectCallStructMethod(
                    connection,
                    Command.kernelIndex,
                    inPtr.baseAddress,
                    Self.structSize,
                    outPtr.baseAddress,
                    &outputSize
                )
            }
        }
        guard kr == kIOReturnSuccess else { throw SMCWriteError.callFailed(kr) }
        guard outputSize >= Self.structSize else { throw SMCWriteError.shortReply }
        return output
    }
}

// MARK: - コマンド処理

private struct CommandOutcome {
    var ok: Bool
    var message: String?
    var error: String?

    static func success(_ message: String? = nil) -> CommandOutcome {
        CommandOutcome(ok: true, message: message, error: nil)
    }

    static func failure(_ error: String) -> CommandOutcome {
        CommandOutcome(ok: false, message: nil, error: error)
    }

    var jsonLine: Data {
        var object: [String: Any] = ["ok": ok]
        if let message = message { object["message"] = message }
        if let error = error { object["error"] = error }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            ?? Data("{\"ok\":false}".utf8)
        var line = data
        line.append(0x0A)
        return line
    }
}

private func isJSONBoolean(_ number: NSNumber) -> Bool {
    CFGetTypeID(number) == CFBooleanGetTypeID()
}

// MARK: - サーバー

private final class HelperServer {
    private let writer: LEDWriter
    private let options: Options
    private let stateQueue = DispatchQueue(label: "studiolamp.helper.state")
    private let acceptQueue = DispatchQueue(label: "studiolamp.helper.accept")

    private var listenFD: Int32 = -1
    private var ownsSocket = false
    private var lastCommandAt = Date()
    private var idleRestored = false
    private var brightnessFailureStreak = 0
    private var stopped = false
    private var idleTimer: DispatchSourceTimer?
    private var signalSources: [DispatchSourceSignal] = []

    init(writer: LEDWriter, options: Options) {
        self.writer = writer
        self.options = options
    }

    func start() throws {
        try openSocket()

        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.checkIdle() }
        timer.resume()
        idleTimer = timer

        installSignalHandlers()

        acceptQueue.async { [weak self] in self?.acceptLoop() }
        log("起動 socket=\(options.socketPath) idle=\(Int(options.idleTimeout))秒"
            + " mode=\(options.mockRecordPath == nil ? "smc" : "mock")")
    }

    // MARK: ソケット

    private func openSocket() throws {
        let path = options.socketPath
        var info = stat()
        if lstat(path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFSOCK else {
                throw HelperStartupError.socketFailed("既存の非ソケットファイルは触りません: \(path)")
            }
            unlink(path)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw HelperStartupError.socketFailed("socket() errno=\(errno)")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            throw HelperStartupError.socketFailed("パスが長すぎます: \(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in bytes.enumerated() {
                buffer[index] = byte
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            close(fd)
            throw HelperStartupError.socketFailed("bind errno=\(code)")
        }

        do {
            try applySocketPermissions(path)
        } catch {
            close(fd)
            unlink(path)
            throw error
        }

        guard listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw HelperStartupError.socketFailed("listen errno=\(code)")
        }

        listenFD = fd
        ownsSocket = true
    }

    /// root:<ログインユーザーのグループ> 0660。グループ未指定なら 0600。
    private func applySocketPermissions(_ path: String) throws {
        if let groupName = options.groupName {
            let gid: gid_t
            if let numeric = gid_t(groupName) {
                gid = numeric
            } else if let entry = getgrnam(groupName) {
                gid = entry.pointee.gr_gid
            } else {
                throw HelperStartupError.groupFailed("\(groupName) が見つかりません")
            }
            guard chown(path, 0, gid) == 0 else {
                throw HelperStartupError.socketFailed("chown errno=\(errno)")
            }
            guard chmod(path, 0o660) == 0 else {
                throw HelperStartupError.socketFailed("chmod errno=\(errno)")
            }
        } else {
            guard chmod(path, 0o600) == 0 else {
                throw HelperStartupError.socketFailed("chmod errno=\(errno)")
            }
        }
    }

    // MARK: 受付

    private func acceptLoop() {
        while !stopped {
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else {
                if stopped { break }
                if errno == EINTR { continue }
                log("accept 失敗 errno=\(errno)")
                continue
            }
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                       socklen_t(MemoryLayout<Int32>.size))
            // アプリは 20 Hz で送る。30 秒沈黙したら切断とみなす。
            var timeout = timeval(tv_sec: 30, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                       socklen_t(MemoryLayout<timeval>.size))
            serve(clientFD)
            close(clientFD)
        }
    }

    private func serve(_ fd: Int32) {
        var buffer = Data()
        while !stopped {
            guard let line = readLine(fd: fd, buffer: &buffer) else { return }
            // acceptLoop は終わらない 1 つの GCD ブロック内で回るため、自動解放プールが
            // 一度も空にならない。要求 1 件ごとに明示的なプールで包み、JSON 解析・応答生成・
            // ログで生じる一時オブジェクトをその場で解放する（無いと 1 件あたり数 KB 漏れる）。
            let response = autoreleasepool {
                stateQueue.sync { execute(line: line) }.jsonLine
            }
            let wrote: Bool = response.withUnsafeBytes { pointer in
                guard let base = pointer.baseAddress else { return false }
                var sent = 0
                while sent < response.count {
                    let n = write(fd, base.advanced(by: sent), response.count - sent)
                    if n <= 0 { return false }
                    sent += n
                }
                return true
            }
            if !wrote { return }
        }
    }

    private func readLine(fd: Int32, buffer: inout Data) -> Data? {
        while true {
            if let index = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<index]
                buffer.removeSubrange(buffer.startIndex...index)
                return Data(line)
            }
            if buffer.count > 64 * 1024 {
                log("要求が大きすぎるため切断")
                return nil
            }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = read(fd, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { return nil }
            buffer.append(chunk, count: count)
        }
    }

    // MARK: コマンド

    /// stateQueue 上でのみ呼ばれる。
    private func execute(line: Data) -> CommandOutcome {
        defer {
            lastCommandAt = Date()
            idleRestored = false
        }

        guard let object = try? JSONSerialization.jsonObject(with: line),
              let dictionary = object as? [String: Any] else {
            log("拒否: JSON を解釈できない")
            return .failure("JSON を解釈できません")
        }
        guard let cmd = dictionary["cmd"] as? String else {
            log("拒否: cmd がない")
            return .failure("cmd を指定してください")
        }

        switch cmd {
        case "ping":
            guard dictionary.count == 1 else { return reject("ping に余分なフィールド") }
            return .success("pong")

        case "restore":
            guard dictionary.count == 1 else { return reject("restore に余分なフィールド") }
            do {
                try writer.restore()
                log("restore ok")
                return .success()
            } catch {
                log("restore 失敗: \(error)")
                return .failure("\(error)")
            }

        case "set_brightness":
            guard Set(dictionary.keys) == ["cmd", "value"] else {
                return reject("set_brightness のフィールドが不正")
            }
            guard let number = dictionary["value"] as? NSNumber, !isJSONBoolean(number) else {
                return reject("value が数値でない")
            }
            let value = number.doubleValue
            guard value.rounded() == value, value >= 0, value <= 65535 else {
                return reject("value は 0..65535 の整数")
            }
            // アプリは 20 Hz で送るため、成功は記録しない。失敗も連続中は最初の 1 件だけ記録し、
            // 復帰時に連続失敗数を 1 行で残す（ログが際限なく育つのを防ぐ）。
            do {
                try writer.setBrightness(UInt16(value))
                if brightnessFailureStreak > 0 {
                    log("set_brightness 復帰（直前に \(brightnessFailureStreak) 回連続失敗）")
                    brightnessFailureStreak = 0
                }
                return .success()
            } catch {
                if brightnessFailureStreak == 0 {
                    log("set_brightness \(Int(value)) 失敗: \(error)（以降の連続失敗は復帰まで記録しない）")
                }
                brightnessFailureStreak += 1
                return .failure("\(error)")
            }

        case "power":
            guard Set(dictionary.keys) == ["cmd", "on"] else {
                return reject("power のフィールドが不正")
            }
            guard let number = dictionary["on"] as? NSNumber, isJSONBoolean(number) else {
                return reject("on は true / false")
            }
            let on = number.boolValue
            do {
                try writer.setPower(on: on)
                log("power on=\(on) ok")
                return .success()
            } catch {
                log("power on=\(on) 失敗: \(error)")
                return .failure("\(error)")
            }

        default:
            return reject("未知の cmd: \(cmd)")
        }
    }

    private func reject(_ message: String) -> CommandOutcome {
        log("拒否: \(message)")
        return .failure(message)
    }

    // MARK: アイドル復帰

    /// stateQueue 上でのみ呼ばれる。
    private func checkIdle() {
        guard !stopped, !idleRestored else { return }
        guard Date().timeIntervalSince(lastCommandAt) >= options.idleTimeout else { return }
        do {
            try writer.restore()
            log("無通信 \(Int(options.idleTimeout)) 秒のため restore")
        } catch {
            log("無通信 restore 失敗: \(error)")
        }
        // 失敗しても毎秒の再試行でログを溢れさせない。次のコマンドで再開する。
        idleRestored = true
    }

    // MARK: 終了

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig,
                                                         queue: DispatchQueue.global())
            source.setEventHandler { [weak self] in self?.terminate() }
            source.resume()
            signalSources.append(source)
        }
    }

    private func terminate() {
        stateQueue.sync {
            guard !stopped else { return }
            stopped = true
            do {
                try writer.restore()
                log("終了時 restore ok")
            } catch {
                log("終了時 restore 失敗: \(error)")
            }
        }
        if listenFD >= 0 {
            shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
            listenFD = -1
        }
        if ownsSocket {
            unlink(options.socketPath)
            ownsSocket = false
        }
        log("終了")
        exit(0)
    }
}

// MARK: - エントリポイント

private func run() throws {
    let options = try parseOptions()

    let writer: LEDWriter
    if let recordPath = options.mockRecordPath {
        guard let mock = MockLEDWriter(recordPath: recordPath) else {
            throw HelperStartupError.mockFileFailed(recordPath)
        }
        writer = mock
        log("--mock モード: SMC へは書きません。記録先 \(recordPath)")
    } else {
        guard let smc = SMCLEDWriter() else {
            throw HelperStartupError.smcUnavailable
        }
        writer = smc
    }

    let server = HelperServer(writer: writer, options: options)
    try server.start()

    // シグナル用のソースを保持したまま待つ。
    dispatchMain()
}

do {
    try run()
} catch {
    log("起動失敗: \(error)")
    exit(1)
}
