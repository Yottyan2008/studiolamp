import Foundation

/// Unix ドメインソケットのサーバー。1 接続 = 1 行 JSON。
///
/// localhost の TCP ポートは開かない。外部ネットワークへは送らない。
public final class EventServer {
    public typealias Handler = (LampRequest) -> LampResponse

    private let path: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "StudioLamp.EventServer")
    private var listenFD: Int32 = -1
    private var running = false
    /// 自分が bind したソケットだけを stop 時に消すためのフラグ。
    private var ownsSocket = false

    public init(path: String = AppPaths.socketFile.path, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    public var socketPath: String { path }

    public enum ServerError: Error, CustomStringConvertible {
        case alreadyRunning(String)

        public var description: String {
            switch self {
            case .alreadyRunning(let path):
                return "既に別の StudioLamp がソケットを使っています: \(path)"
            }
        }
    }

    public func start() throws {
        guard !running else { return }
        try AppPaths.ensureAppSupportDirectory()

        // 生きているソケットがあれば二重起動とみなして譲る。
        if Self.isSocketAlive(path) {
            throw ServerError.alreadyRunning(path)
        }
        // 前回の残骸なら消す。ソケット以外のファイルは絶対に触らない。
        Self.removeIfSocket(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(.ENOTSOCK)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in pathBytes.enumerated() {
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
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }

        // 自分のユーザーだけが接続できるようにする。
        chmod(path, 0o600)

        guard listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }

        listenFD = fd
        running = true
        ownsSocket = true

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    public func stop() {
        running = false
        if listenFD >= 0 {
            shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
            listenFD = -1
        }
        // 別プロセスのソケットを消さないよう、自分が bind した場合だけ unlink する。
        if ownsSocket {
            Self.removeIfSocket(path)
            ownsSocket = false
        }
    }

    deinit {
        if listenFD >= 0 {
            close(listenFD)
        }
        if ownsSocket {
            Self.removeIfSocket(path)
        }
    }

    /// パスが Unix ソケットのときだけ消す（設定ミスで通常ファイルを消さないため）。
    private static func removeIfSocket(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFSOCK else { return }
        unlink(path)
    }

    // MARK: - 内部

    private static func isSocketAlive(_ path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in bytes.enumerated() { buffer[index] = byte }
        }
        let result = withUnsafePointer(to: &addr) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 {
            shutdown(fd, SHUT_RDWR)
            return true
        }
        return false
    }

    private func acceptLoop() {
        while running {
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else {
                if running { continue } else { break }
            }
            // 相手が先に閉じても SIGPIPE でプロセスを落とさない。
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            handleClient(clientFD)
            close(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        // 応答しないクライアントで受付を止めないよう、読み取りに上限時間を置く。
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let limit = 64 * 1024

        // 1 行（改行まで）読む。上限を超えたら打ち切る。
        while data.count < limit {
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
            if data.contains(0x0A) { break }
        }

        let line = data.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: true).first ?? Data()
        let response: LampResponse
        if line.isEmpty {
            response = .failure("空の要求です")
        } else if let request = try? LampProtocol.decodeRequest(Data(line)) {
            response = handler(request)
        } else {
            response = .failure("JSON を解釈できません")
        }

        guard let out = try? LampProtocol.encodeLine(response) else { return }
        out.withUnsafeBytes { pointer in
            guard let base = pointer.baseAddress else { return }
            var sent = 0
            while sent < out.count {
                let n = write(fd, base.advanced(by: sent), out.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

/// `lampctl` 側のクライアント。
public enum SocketClient {
    public enum ClientError: Error, CustomStringConvertible {
        case socketMissing(String)
        case connectFailed(Int32)
        case writeFailed
        case noResponse

        public var description: String {
            switch self {
            case .socketMissing(let path):
                return "StudioLamp が起動していないようです（ソケットがありません: \(path)）"
            case .connectFailed(let code):
                return "ソケットに接続できません (errno=\(code))"
            case .writeFailed:
                return "要求を送れません"
            case .noResponse:
                return "応答がありません"
            }
        }
    }

    /// 1 行 JSON を送って 1 行 JSON を受ける。
    public static func send(_ request: LampRequest, path: String = AppPaths.socketFile.path) throws -> LampResponse {
        guard FileManager.default.fileExists(atPath: path) else {
            throw ClientError.socketMissing(path)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.connectFailed(errno) }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw ClientError.socketMissing(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in pathBytes.enumerated() {
                buffer[index] = byte
            }
        }

        let result = withUnsafePointer(to: &addr) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw ClientError.connectFailed(errno) }

        let payload = try LampProtocol.encodeLine(request)
        let wrote: Int = payload.withUnsafeBytes { pointer in
            guard let base = pointer.baseAddress else { return -1 }
            return write(fd, base, payload.count)
        }
        guard wrote == payload.count else { throw ClientError.writeFailed }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 512 * 1024 {
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
            if data.contains(0x0A) { break }
        }

        guard let line = data.split(separator: 0x0A).first,
              let response = try? LampProtocol.decodeLine(Data(line)) else {
            throw ClientError.noResponse
        }
        return response
    }
}

extension LampProtocol {
    public static func decodeLine(_ data: Data) throws -> LampResponse {
        try decoder.decode(LampResponse.self, from: data)
    }
}
