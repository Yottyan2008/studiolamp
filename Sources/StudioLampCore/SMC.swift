import Foundation
import IOKit

/// 読み取り専用の AppleSMC クライアント。
///
/// このファイルには SMC への書き込み経路を一切持たせない。
/// 使用するユーザークライアントセレクタは 2 (ReadKeyInfo) と 5 (ReadKeyBytes) のみ。
/// Apple の公開サンプル（SMC user client）と同じ 80 バイトの構造体レイアウトを使う。
public enum SMCError: Error, CustomStringConvertible {
    case serviceNotFound
    case openFailed(kern_return_t)
    case callFailed(kern_return_t)
    case keyNotSupported(String)
    case smcResult(code: UInt8, key: String)
    case shortReply

    public var description: String {
        switch self {
        case .serviceNotFound:
            return "AppleSMC サービスが見つからない"
        case .openFailed(let kr):
            return "AppleSMC を開けない (kr=0x\(String(kr, radix: 16)))"
        case .callFailed(let kr):
            return "AppleSMC 呼び出し失敗 (kr=0x\(String(kr, radix: 16)))"
        case .keyNotSupported(let key):
            return "キー \(key) は存在しない"
        case .smcResult(let code, let key):
            return "キー \(key) の読み取り結果コード \(code)"
        case .shortReply:
            return "AppleSMC の応答が短い"
        }
    }
}

public struct SMCReading: Equatable {
    public let key: String
    public let dataType: String
    public let bytes: [UInt8]

    /// SMC の型に応じて数値へ変換する。変換できない型は nil。
    public var number: Double? {
        switch dataType {
        case "flt ":
            guard bytes.count >= 4 else { return nil }
            let raw = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
            return Double(Float(bitPattern: raw))
        case "sp78", "fp88":
            guard bytes.count >= 2 else { return nil }
            let raw = Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
            return Double(raw) / 256.0
        case "fpe2":
            guard bytes.count >= 2 else { return nil }
            let raw = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
            return Double(raw) / 4.0
        case "ui8 ", "ui8\0":
            guard let b = bytes.first else { return nil }
            return Double(b)
        case "ui16":
            guard bytes.count >= 2 else { return nil }
            return Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
        case "ui32":
            guard bytes.count >= 4 else { return nil }
            var v: UInt32 = 0
            for i in 0..<4 { v = (v << 8) | UInt32(bytes[i]) }
            return Double(v)
        case "ui64":
            guard bytes.count >= 8 else { return nil }
            var v: UInt64 = 0
            for i in 0..<8 { v = (v << 8) | UInt64(bytes[i]) }
            return Double(v)
        case "si8 ", "si8\0":
            guard let b = bytes.first else { return nil }
            return Double(Int8(bitPattern: b))
        case "si16":
            guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1])))
        case "si32":
            guard bytes.count >= 4 else { return nil }
            var v: UInt32 = 0
            for i in 0..<4 { v = (v << 8) | UInt32(bytes[i]) }
            return Double(Int32(bitPattern: v))
        default:
            return nil
        }
    }
}

public final class SMCClient {
    /// Apple の SMC ユーザークライアントが使う構造体サイズ。
    private static let structSize = 80

    // 構造体内の固定オフセット（C 側の struct レイアウトと一致することを確認済み）
    private enum Offset {
        static let key = 0
        static let keyInfoDataSize = 28
        static let keyInfoDataType = 32
        static let keyInfoAttributes = 36
        static let result = 40
        static let data8 = 42
        static let bytes = 48
    }

    /// AppleSMC のユーザークライアントは常にセレクタ 2 を使い、
    /// 実行するコマンドを構造体の data8 に入れる。
    private enum Command {
        static let kernelIndex: UInt32 = 2
        static let readBytes: UInt8 = 5
        static let readKeyInfo: UInt8 = 9
    }

    private var connection: io_connect_t = 0
    private let lock = NSLock()
    private var infoCache: [String: (size: UInt32, type: String)] = [:]

    public init?() {
        guard let conn = Self.openConnection() else { return nil }
        connection = conn
    }

    deinit {
        if connection != 0 {
            IOServiceClose(connection)
        }
    }

    private static func openConnection() -> io_connect_t? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        guard kr == kIOReturnSuccess else { return nil }
        return conn
    }

    public var isOpen: Bool { connection != 0 }

    // MARK: - 呼び出し

    private static func makeInput(key: String, command: UInt8) -> [UInt8] {
        var input = [UInt8](repeating: 0, count: structSize)
        let chars = Array(key.utf8)
        guard chars.count == 4 else { return input }
        // SMC のキーは 4 文字を上位バイトから並べた UInt32
        let value = (UInt32(chars[0]) << 24) | (UInt32(chars[1]) << 16) | (UInt32(chars[2]) << 8) | UInt32(chars[3])
        for i in 0..<4 {
            input[Offset.key + i] = UInt8((value >> (8 * UInt32(i))) & 0xff)
        }
        input[Offset.data8] = command
        return input
    }

    private func call(input: [UInt8]) throws -> [UInt8] {
        guard connection != 0 else { throw SMCError.serviceNotFound }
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
        guard kr == kIOReturnSuccess else { throw SMCError.callFailed(kr) }
        guard outputSize >= Self.structSize else { throw SMCError.shortReply }
        return output
    }

    private static func dataTypeString(from output: [UInt8]) -> String {
        // dataType は 4 文字を上位バイトから並べた UInt32。メモリ上はリトルエンディアン。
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

    private func keyInfo(_ key: String) throws -> (size: UInt32, type: String) {
        lock.lock()
        if let cached = infoCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let output = try call(input: Self.makeInput(key: key, command: Command.readKeyInfo))
        let result = output[Offset.result]
        guard result == 0 else { throw SMCError.smcResult(code: result, key: key) }

        let size = UInt32(output[Offset.keyInfoDataSize])
            | (UInt32(output[Offset.keyInfoDataSize + 1]) << 8)
            | (UInt32(output[Offset.keyInfoDataSize + 2]) << 16)
            | (UInt32(output[Offset.keyInfoDataSize + 3]) << 24)
        let type = Self.dataTypeString(from: output)

        // データサイズ 0 / 32 超は異常。キャッシュしない。
        guard size > 0, size <= 32 else { throw SMCError.keyNotSupported(key) }

        let info = (size: size, type: type)
        lock.lock()
        infoCache[key] = info
        lock.unlock()
        return info
    }

    /// 読み取り専用。指定キーの生データを返す。
    public func readRaw(_ key: String) -> SMCReading? {
        guard key.utf8.count == 4 else { return nil }
        do {
            let info = try keyInfo(key)
            var input = Self.makeInput(key: key, command: Command.readBytes)

            // keyInfo を入力側にもコピーする（Apple サンプルと同じ手順）
            let sizeBytes = info.size
            for i in 0..<4 {
                input[Offset.keyInfoDataSize + i] = UInt8((sizeBytes >> (8 * UInt32(i))) & 0xff)
            }
            let typeBytes = Array(info.type.utf8)
            for i in 0..<min(4, typeBytes.count) {
                input[Offset.keyInfoDataType + i] = typeBytes[i]
            }

            let output = try call(input: input)
            let result = output[Offset.result]
            guard result == 0 else { return nil }

            let count = Int(info.size)
            guard output.count >= Offset.bytes + count else { return nil }
            let data = Array(output[Offset.bytes..<(Offset.bytes + count)])
            return SMCReading(key: key, dataType: info.type, bytes: data)
        } catch {
            if ProcessInfo.processInfo.environment["STUDIOLAMP_SMC_DEBUG"] != nil {
                FileHandle.standardError.write(Data("SMC \(key): \(error)\n".utf8))
            }
            return nil
        }
    }

    /// 読み取り専用。数値として読める場合のみ値を返す。
    public func readNumber(_ key: String) -> Double? {
        readRaw(key)?.number
    }

    /// 読み取り専用。キーが存在し読めるか。
    public func exists(_ key: String) -> Bool {
        (try? keyInfo(key)) != nil
    }

    /// 接続を破棄して作り直す（スリープ復帰後の保険）。
    public func reconnect() {
        lock.lock()
        if connection != 0 {
            IOServiceClose(connection)
            connection = 0
        }
        infoCache.removeAll()
        if let conn = Self.openConnection() {
            connection = conn
        }
        lock.unlock()
    }
}
