import Foundation

// MARK: - イベント入力チャンネル

public enum EventChannel: String, Codable, CaseIterable, Sendable {
    case socket = "socket"
    case file = "file"
    /// 返答待ちタイマー（waits.json ＋ アプリ内の期限計算）。
    case timer = "timer"
}

// MARK: - events.json パーサー

public enum EventsParserError: Error, CustomStringConvertible {
    case invalidVersion(Int)
    case malformedJSON(String)

    public var description: String {
        switch self {
        case .invalidVersion(let v):
            return "events.json の未知のバージョンです: \(v)"
        case .malformedJSON(let msg):
            return "events.json の構文が不正です: \(msg)"
        }
    }
}

public struct EventFileSessionItem: Decodable {
    public var state: String
    public var source: String?
    public var updatedAt: String
    public var ttl: Double?
    public var pattern: PatternConfigPayload?
}

public struct EventsFilePayload: Decodable {
    public var version: Int
    public var sessions: [String: EventFileSessionItem]
}

public enum EventsFileParser {
    private static let isoParsers: [ISO8601DateFormatter] = {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return [f1, f2]
    }()

    public static func parseDate(_ string: String) -> Date? {
        for parser in isoParsers {
            if let date = parser.date(from: string) {
                return date
            }
        }
        return nil
    }

    /// events.json のデータを解析し、有効なファイルセッションの一覧を返す。
    /// - 未知の state、構文不正な日付、期限切れの項目は除外される。
    /// - JSON 全体の構文エラーや version 不正時は例外を投げる（呼び出し側で直前の状態を維持する）。
    public static func parse(data: Data, now: Date = Date()) throws -> [SessionEntry] {
        let payload: EventsFilePayload
        do {
            payload = try JSONDecoder().decode(EventsFilePayload.self, from: data)
        } catch {
            throw EventsParserError.malformedJSON("\(error)")
        }

        guard payload.version == 1 else {
            throw EventsParserError.invalidVersion(payload.version)
        }

        var results: [SessionEntry] = []

        for (sessionID, item) in payload.sessions {
            // state は既存の状態名（waiting_permission／waiting_input／error／finished／idle）のみ有効
            guard let state = LampState(rawValue: item.state), state != .base else {
                continue
            }

            guard let updatedDate = parseDate(item.updatedAt) else {
                continue
            }

            let effectiveTTL: TimeInterval
            if let requestedTTL = item.ttl {
                guard requestedTTL >= 1 else { continue }
                if state == .finished {
                    effectiveTTL = min(requestedTTL, state.maxTTL)
                } else {
                    effectiveTTL = min(requestedTTL, state.maxTTL)
                }
            } else {
                effectiveTTL = state.defaultTTL
            }

            let expiresAt = updatedDate.addingTimeInterval(effectiveTTL)
            // 期限切れの項目は表示計算から除外する
            guard expiresAt > now else {
                continue
            }

            let source = item.source?.isEmpty == false ? item.source! : "file"

            let entry = SessionEntry(
                sessionID: sessionID,
                state: state,
                source: source,
                startedAt: updatedDate,
                updatedAt: updatedDate,
                expiresAt: expiresAt,
                channel: .file,
                pattern: item.pattern.flatMap(PatternConfig.init(payload:))
            )
            results.append(entry)
        }

        return results
    }
}
