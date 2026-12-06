import Foundation
import Darwin

// MARK: - 特権ヘルパーとの通信用（クライアント側のみ）
//
// このファイルには SMC の書き込み経路を置かない。アプリ本体はヘルパーの
// Unix ソケットへ 1 行 JSON を送るだけで、SMC には触らない。

public enum HelperPaths {
    /// ヘルパーが作るソケット（root 所有、ログインユーザーのグループ、0660）。
    public static let defaultSocketPath = "/var/run/studiolamp-helper.sock"

    /// テスト等で隔離したい場合のみ `STUDIOLAMP_HELPER_SOCKET` で上書きできる。
    public static var socketPath: String {
        if let override = ProcessInfo.processInfo.environment["STUDIOLAMP_HELPER_SOCKET"],
           !override.isEmpty {
            return override
        }
        return defaultSocketPath
    }
}

/// ヘルパーが受け付けるコマンド。これ以外は送らない。
public enum HelperCommand: Equatable, Sendable {
    /// `LSLB` へ 0…65535 を書く。
    case setBrightness(UInt16)
    /// `LSOO` へオン／オフを書く。
    case power(Bool)
    /// `LSLB=65535` に戻し、`LSOO` をオン側へ。
    case restore
    /// 生死確認。
    case ping

    public var jsonObject: [String: Any] {
        switch self {
        case .setBrightness(let value):
            return ["cmd": "set_brightness", "value": Int(value)]
        case .power(let on):
            return ["cmd": "power", "on": on]
        case .restore:
            return ["cmd": "restore"]
        case .ping:
            return ["cmd": "ping"]
        }
    }
}

public struct HelperResponse: Equatable, Sendable {
    public var ok: Bool
    public var message: String?
    public var error: String?

    public init(ok: Bool, message: String? = nil, error: String? = nil) {
        self.ok = ok
        self.message = message
        self.error = error
    }
}

public enum HelperClientError: Error, CustomStringConvertible {
    case socketMissing(String)
    case socketCreateFailed(Int32)
    case connectFailed(Int32)
    case encodeFailed
    case writeFailed
    case sendTimeout
    case noResponse
    case invalidResponse

    public var description: String {
        switch self {
        case .socketMissing(let path):
            return "ヘルパーのソケットがありません: \(path)"
        case .socketCreateFailed(let code):
            return "ソケットを作れません (errno=\(code))"
        case .connectFailed(let code):
            return "ヘルパーに接続できません (errno=\(code))"
        case .encodeFailed:
            return "要求を JSON にできません"
        case .writeFailed:
            return "要求を送れません"
        case .sendTimeout:
            return "ヘルパーの応答がありません"
        case .noResponse:
            return "ヘルパーが接続を閉じました"
        case .invalidResponse:
            return "ヘルパーの応答を解釈できません"
        }
    }
}

/// ヘルパーへの 1 本の接続。アプリはこれを保持して 20 Hz で書き込む。
///
/// 応答が遅い／接続が切れた場合は例外を返す。呼び出し側は接続を捨てて
/// mock へフォールバックする。
public final class HelperConnection {
    private var fd: Int32 = -1
    private let path: String
    private let lock = NSLock()

    public init?(path: String = HelperPaths.socketPath) {
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else { return nil }

        var noSigPipe: Int32 = 1
        setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                   socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
        setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        setsockopt(socketFD, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(socketFD)
            return nil
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in bytes.enumerated() {
                buffer[index] = byte
            }
        }

        let result = withUnsafePointer(to: &addr) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(socketFD, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(socketFD)
            return nil
        }

        fd = socketFD
        self.path = path
    }

    deinit {
        close()
    }

    public var isOpen: Bool { fd >= 0 }

    /// 1 行 JSON を送って 1 行 JSON を受ける。スレッド安全。
    public func send(_ command: HelperCommand) throws -> HelperResponse {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { throw HelperClientError.connectFailed(EBADF) }

        let object = command.jsonObject
        guard let body = try? JSONSerialization.data(withJSONObject: object,
                                                    options: [.sortedKeys]) else {
            throw HelperClientError.encodeFailed
        }
        var payload = body
        payload.append(0x0A)

        let wrote: Int = payload.withUnsafeBytes { pointer in
            guard let base = pointer.baseAddress else { return -1 }
            var sent = 0
            while sent < payload.count {
                let n = write(fd, base.advanced(by: sent), payload.count - sent)
                if n <= 0 { return n }
                sent += n
            }
            return sent
        }
        guard wrote == payload.count else { throw HelperClientError.writeFailed }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 64 * 1024 {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                throw HelperClientError.sendTimeout
            }
            if count == 0 {
                throw HelperClientError.noResponse
            }
            data.append(buffer, count: count)
            if data.contains(0x0A) { break }
        }
        guard let line = data.split(separator: 0x0A, maxSplits: 1).first,
              let object = try? JSONSerialization.jsonObject(with: Data(line)),
              let dictionary = object as? [String: Any] else {
            throw HelperClientError.invalidResponse
        }
        return HelperResponse(
            ok: dictionary["ok"] as? Bool ?? false,
            message: dictionary["message"] as? String,
            error: dictionary["error"] as? String
        )
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
            fd = -1
        }
    }
}
