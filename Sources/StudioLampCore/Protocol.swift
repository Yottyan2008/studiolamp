import Foundation

// MARK: - 1 行 JSON プロトコル

/// `lampctl` と Unix ソケットで受ける要求。
/// 例: {"cmd":"event","state":"waiting_permission","source":"claude-code","session":"abc","ttl":600}
public struct LampRequest: Codable, Equatable, Sendable {
    public var cmd: String
    public var state: String?
    public var source: String?
    public var session: String?
    public var ttl: Double?

    public init(cmd: String,
                state: String? = nil,
                source: String? = nil,
                session: String? = nil,
                ttl: Double? = nil) {
        self.cmd = cmd
        self.state = state
        self.source = source
        self.session = session
        self.ttl = ttl
    }
}

public struct SessionStatus: Codable, Equatable, Sendable {
    public var session: String
    public var state: String
    public var source: String
    public var expiresIn: Double
    public var channel: String?

    public init(session: String, state: String, source: String, expiresIn: Double, channel: String? = nil) {
        self.session = session
        self.state = state
        self.source = source
        self.expiresIn = expiresIn
        self.channel = channel
    }
}

public struct HistoryStatus: Codable, Equatable, Sendable {
    public var time: String
    public var action: String
    public var state: String?
    public var source: String
    public var session: String
    public var channel: String?

    public init(time: String, action: String, state: String? = nil, source: String, session: String, channel: String? = nil) {
        self.time = time
        self.action = action
        self.state = state
        self.source = source
        self.session = session
        self.channel = channel
    }
}

public struct TemperatureStatus: Codable, Equatable, Sendable {
    public var value: String
    public var details: [String: String]
}

public struct LampStatus: Codable, Equatable, Sendable {
    public var display: String
    public var displayName: String
    public var reason: String
    public var count: Int
    public var brightness: Int
    public var baseBrightness: Int
    public var backend: String
    public var representative: String
    /// 代表温度の表示値（例 "52°"）。読めない場合は nil。
    public var representativeValue: String? = nil
    public var temperatures: [String: TemperatureStatus]
    public var fans: [String]
    public var sensorUpdatedAt: String?
    public var sensorError: String?
    public var sessions: [SessionStatus]
    public var history: [HistoryStatus]
    public var socket: String
    public var patternMode: String? = nil
    /// 返答待ちタイマー（waits.json に載っているセッション）。
    public var timers: [TimerStatus]? = nil
}

public struct TimerStatus: Codable, Equatable, Sendable {
    public var session: String
    public var cwd: String
    /// タイマー分数。nil は OFF。
    public var minutes: Int?
    /// 期限までの残り秒（期限切れ・OFF は 0）。
    public var remaining: Double
    public var expired: Bool
    public var dismissed: Bool

    public init(session: String, cwd: String, minutes: Int?, remaining: Double, expired: Bool, dismissed: Bool) {
        self.session = session
        self.cwd = cwd
        self.minutes = minutes
        self.remaining = remaining
        self.expired = expired
        self.dismissed = dismissed
    }
}

public struct LampResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var status: LampStatus?

    public init(ok: Bool, error: String? = nil, message: String? = nil, status: LampStatus? = nil) {
        self.ok = ok
        self.error = error
        self.message = message
        self.status = status
    }

    public static func failure(_ message: String) -> LampResponse {
        LampResponse(ok: false, error: message)
    }
}

public enum LampProtocol {
    public static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    public static let decoder = JSONDecoder()

    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    public static func decodeRequest(_ data: Data) throws -> LampRequest {
        try decoder.decode(LampRequest.self, from: data)
    }

    public static func isoString(_ date: Date?) -> String? {
        guard let date = date else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
