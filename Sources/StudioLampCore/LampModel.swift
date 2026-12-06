import Foundation

// MARK: - 状態

/// ランプの状態。優先度が高いものだけが表示される。
public enum LampState: String, Codable, CaseIterable, Sendable {
    case waitingPermission = "waiting_permission"
    case error
    case waitingInput = "waiting_input"
    case finished
    case idle
    case base
    /// 返答待ちタイマーの期限切れ（フックの Stop から既定 50 分）。
    /// プロンプトキャッシュが切れる前に気づかせるための通知。
    case timerExpired = "timer_expired"

    /// 表示優先度（高い順）。同優先度は `tieBreakOrder` の小さい方を採る。
    public var priority: Int {
        switch self {
        case .waitingPermission: return 3
        case .error: return 3
        case .timerExpired: return 3
        case .waitingInput: return 2
        case .finished: return 1
        case .idle: return 0
        case .base: return 0
        }
    }

    /// 同優先度（waiting_permission と error）が同時に来た場合の決定順。
    /// 仕様に明記が無いため、許可待ちを先に出す固定ルールにしている（README 参照）。
    public var tieBreakOrder: Int {
        switch self {
        case .waitingPermission: return 0
        case .error: return 1
        case .timerExpired: return 2
        case .waitingInput: return 3
        case .finished: return 4
        case .idle: return 5
        case .base: return 5
        }
    }

    public var defaultTTL: TimeInterval {
        switch self {
        case .waitingPermission: return 600
        case .error: return 300
        case .waitingInput: return 600
        case .finished: return 30
        case .idle: return 60
        case .timerExpired: return 3600
        case .base: return .infinity
        }
    }

    /// `--ttl` で延ばせる上限。
    public var maxTTL: TimeInterval {
        switch self {
        case .finished: return 30       // 「30秒で基本状態へ」を固定
        case .base: return 0
        default: return 3600
        }
    }

    public var pattern: LampPattern {
        switch self {
        case .waitingPermission: return .fastPulse
        case .error: return .tripleBlink
        case .waitingInput: return .slowPulse
        case .finished: return .doubleBlink
        case .idle: return .idlePulse
        case .timerExpired: return .heartbeat
        case .base: return .steady
        }
    }

    public var displayName: String {
        switch self {
        case .waitingPermission: return "許可待ち"
        case .error: return "エラー"
        case .waitingInput: return "入力待ち"
        case .finished: return "完了"
        case .idle: return "アイドル（放置）"
        case .timerExpired: return "返答待ち期限切れ"
        case .base: return "基本状態"
        }
    }

    /// メニューバーアイコン用（SF Symbol）。
    public var symbolName: String {
        switch self {
        case .waitingPermission: return "hand.raised.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .waitingInput: return "bubble.left.fill"
        case .finished: return "checkmark.circle.fill"
        case .idle: return "moon.zzz.fill"
        case .timerExpired: return "hourglass.circle.fill"
        case .base: return "thermometer.medium"
        }
    }
}

// MARK: - 点灯パターン

public enum LampPattern: String, Codable, Sendable {
    case steady
    case fastPulse
    case slowPulse
    case tripleBlink
    case doubleBlink
    case idlePulse
    case heartbeat
}

public enum LampPatterns {
    /// 状態と設定テーブルに基づく波形（0…1）。
    public static func waveform(state: LampState, elapsed: TimeInterval, table: PatternTable = .default) -> Double {
        table.config(for: state).waveform(elapsed: elapsed)
    }

    /// 状態と設定テーブルに基づく実際の LED 出力（0…1）。`波形 × 基本輝度`。
    public static func brightness(state: LampState, elapsed: TimeInterval, base: Double, table: PatternTable = .default) -> Double {
        let b = min(1.0, max(0.0, base))
        return waveform(state: state, elapsed: elapsed, table: table) * b
    }

    /// 従来の LampPattern 型による波形取得（後方互換性用）。既定テーブルの波形を返す。
    public static func waveform(pattern: LampPattern, elapsed: TimeInterval) -> Double {
        switch pattern {
        case .steady:
            return PatternTable.default.base.waveform(elapsed: elapsed)
        case .fastPulse:
            return PatternTable.default.waitingPermission.waveform(elapsed: elapsed)
        case .slowPulse:
            return PatternTable.default.waitingInput.waveform(elapsed: elapsed)
        case .tripleBlink:
            return PatternTable.default.error.waveform(elapsed: elapsed)
        case .doubleBlink:
            return PatternTable.default.finished.waveform(elapsed: elapsed)
        case .idlePulse:
            return PatternTable.default.idle.waveform(elapsed: elapsed)
        case .heartbeat:
            return PatternTable.default.timerExpired.waveform(elapsed: elapsed)
        }
    }

    /// 従来の LampPattern 型による明るさ取得（後方互換性用）。
    public static func brightness(pattern: LampPattern, elapsed: TimeInterval, base: Double) -> Double {
        let b = min(1, max(0, base))
        return waveform(pattern: pattern, elapsed: elapsed) * b
    }
}

// MARK: - セッション

public struct SessionEntry: Equatable, Sendable {
    public var sessionID: String
    public var state: LampState
    public var source: String
    public var startedAt: Date
    public var updatedAt: Date
    public var expiresAt: Date
    public var channel: EventChannel
    public var pattern: PatternConfig?

    public init(sessionID: String,
                state: LampState,
                source: String,
                startedAt: Date,
                updatedAt: Date,
                expiresAt: Date,
                channel: EventChannel = .socket,
                pattern: PatternConfig? = nil) {
        self.sessionID = sessionID
        self.state = state
        self.source = source
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.expiresAt = expiresAt
        self.channel = channel
        self.pattern = pattern
    }

    public func isExpired(at now: Date) -> Bool {
        now >= expiresAt
    }

    public func remaining(at now: Date) -> TimeInterval {
        max(0, expiresAt.timeIntervalSince(now))
    }
}

public struct SessionSummary: Equatable, Identifiable, Sendable {
    public var id: String { "\(channel.rawValue):\(sessionID)" }
    public var sessionID: String
    public var state: LampState
    public var source: String
    public var channel: EventChannel
    public var expiresIn: TimeInterval

    public init(sessionID: String,
                state: LampState,
                source: String,
                channel: EventChannel = .socket,
                expiresIn: TimeInterval) {
        self.sessionID = sessionID
        self.state = state
        self.source = source
        self.channel = channel
        self.expiresIn = expiresIn
    }
}

// MARK: - 履歴

public struct LampEventRecord: Equatable, Identifiable, Sendable {
    public enum Action: String, Sendable {
        case event
        case clear
    }

    public var id = UUID()
    public var date: Date
    public var action: Action
    public var state: LampState?
    public var source: String
    public var session: String
    public var channel: EventChannel?

    public init(id: UUID = UUID(),
                date: Date,
                action: Action,
                state: LampState? = nil,
                source: String,
                session: String,
                channel: EventChannel? = nil) {
        self.id = id
        self.date = date
        self.action = action
        self.state = state
        self.source = source
        self.session = session
        self.channel = channel
    }

    public var actionLabel: String {
        switch action {
        case .event: return state?.displayName ?? "イベント"
        case .clear: return "解除"
        }
    }
}

// MARK: - エンジン

public enum LampEngineError: Error, CustomStringConvertible {
    case invalidState(String)
    case baseStateNotAllowed
    case invalidTTL
    case sessionNotFound(String)

    public var description: String {
        switch self {
        case .invalidState(let raw):
            return "未知の状態です: \(raw)"
        case .baseStateNotAllowed:
            return "base はイベントとして指定できません"
        case .invalidTTL:
            return "TTL は 1 秒以上の数値で指定してください"
        case .sessionNotFound(let id):
            return "セッション \(id) は登録されていません"
        }
    }
}

/// 表示解決の結果。
public struct LampSnapshot: Equatable, Sendable {
    public var state: LampState
    public var count: Int
    public var reason: String
    /// 表示状態が切り替わった時刻（点滅アニメーションの起点）。
    public var since: Date
    public var sessions: [SessionSummary]
    public var activePriority: Int
    public var pattern: PatternConfig?
}

/// セッション単位の状態表と優先度解決。
///
/// - 表示は常に 1 つだけ（最高優先度）。
/// - 同じ状態のセッションが複数あってもパターンは変えず、件数だけ持つ。
/// - TTL 切れは `purgeExpired()`（または snapshot 取得時）で自動的に落ちる。
public final class LampEngine {
    public private(set) var sessions: [String: SessionEntry] = [:]
    public private(set) var history: [LampEventRecord] = []
    public let historyLimit: Int

    private let clock: () -> Date
    private var displayState: LampState = .base
    private var displaySince: Date

    public init(historyLimit: Int = 10, clock: @escaping () -> Date = Date.init) {
        self.historyLimit = historyLimit
        self.clock = clock
        self.displaySince = clock()
    }

    public static func storageKey(channel: EventChannel, sessionID: String) -> String {
        "\(channel.rawValue):\(sessionID)"
    }

    // MARK: 受付

    @discardableResult
    public func postEvent(state: LampState,
                          source: String,
                          session: String,
                          ttl: TimeInterval? = nil,
                          channel: EventChannel = .socket) throws -> SessionEntry {
        guard state != .base else { throw LampEngineError.baseStateNotAllowed }
        if let ttl = ttl, !(ttl >= 1) {
            throw LampEngineError.invalidTTL
        }

        let now = clock()
        let effectiveTTL: TimeInterval
        if state == .finished {
            effectiveTTL = min(ttl ?? state.defaultTTL, state.maxTTL)
        } else {
            let requested = ttl ?? state.defaultTTL
            effectiveTTL = min(max(requested, 1), state.maxTTL)
        }

        let key = Self.storageKey(channel: channel, sessionID: session)
        let existing = sessions[key]
        let entry = SessionEntry(
            sessionID: session,
            state: state,
            source: source,
            startedAt: existing?.startedAt ?? now,
            updatedAt: now,
            expiresAt: now.addingTimeInterval(effectiveTTL),
            channel: channel
        )
        sessions[key] = entry
        record(LampEventRecord(date: now, action: .event, state: state, source: source, session: session, channel: channel))
        return entry
    }

    /// セッションの状態を消す。実際に消した場合だけ true。
    @discardableResult
    public func clearSession(_ session: String, channel: EventChannel = .socket) -> Bool {
        let key = Self.storageKey(channel: channel, sessionID: session)
        guard let removed = sessions.removeValue(forKey: key) else { return false }
        let now = clock()
        record(LampEventRecord(date: now, action: .clear, state: removed.state, source: removed.source, session: session, channel: channel))
        return true
    }

    /// events.json から読み取ったファイルセッション群で同期する。
    public func syncFileSessions(_ newEntries: [SessionEntry]) {
        syncSessions(newEntries, channel: .file)
    }

    /// 指定チャンネルのセッション群を宣言的に同期する（一覧に無いものは解除）。
    /// 渡す各エントリの channel は呼び出し側で `channel` に揃えておくこと。
    public func syncSessions(_ newEntries: [SessionEntry], channel: EventChannel) {
        let now = clock()
        let newEntriesByKey = Dictionary(newEntries.map { (Self.storageKey(channel: channel, sessionID: $0.sessionID), $0) },
                                         uniquingKeysWith: { _, last in last })

        // 1. 既存のファイルセッションのうち、新しい一覧に含まれないものを削除し履歴に記録
        let currentFileKeys = sessions.filter { $0.value.channel == channel }.map(\.key)
        for key in currentFileKeys {
            if newEntriesByKey[key] == nil {
                if let removed = sessions.removeValue(forKey: key) {
                    record(LampEventRecord(date: now, action: .clear, state: removed.state, source: removed.source, session: removed.sessionID, channel: channel))
                }
            }
        }

        // 2. 新しいファイルセッションの追加または更新
        for (key, newEntry) in newEntriesByKey {
            if let existing = sessions[key] {
                if existing.state != newEntry.state {
                    sessions[key] = newEntry
                    record(LampEventRecord(date: now, action: .event, state: newEntry.state, source: newEntry.source, session: newEntry.sessionID, channel: channel))
                } else {
                    // 状態が同じ場合は履歴を連投せず、有効期限・更新日時を更新
                    sessions[key] = newEntry
                }
            } else {
                sessions[key] = newEntry
                record(LampEventRecord(date: now, action: .event, state: newEntry.state, source: newEntry.source, session: newEntry.sessionID, channel: channel))
            }
        }
    }

    public func clearAll() {
        sessions.removeAll()
    }

    /// 期限切れを落とし、落としたストレージキーを返す。
    @discardableResult
    public func purgeExpired() -> [String] {
        let now = clock()
        let expired = sessions.filter { $0.value.isExpired(at: now) }.map(\.key)
        for id in expired {
            sessions.removeValue(forKey: id)
        }
        return expired
    }

    private func record(_ record: LampEventRecord) {
        history.insert(record, at: 0)
        if history.count > historyLimit {
            history.removeLast(history.count - historyLimit)
        }
    }

    // MARK: 表示解決

    public func snapshot() -> LampSnapshot {
        purgeExpired()
        let now = clock()

        // 候補 = 生存している基本状態以外。優先度 → 同優先度の固定順で決める。
        let candidates = sessions.values
            .filter { $0.state != .base && $0.state != .finished }
        let finishedCandidates = sessions.values.filter { $0.state == .finished }
        let all = candidates + finishedCandidates

        guard let winner = all.max(by: { lhs, rhs in
            if lhs.state.priority != rhs.state.priority {
                return lhs.state.priority < rhs.state.priority
            }
            // 同優先度は固定順（tieBreakOrder が小さい方）を優先。
            if lhs.state.tieBreakOrder != rhs.state.tieBreakOrder {
                return lhs.state.tieBreakOrder > rhs.state.tieBreakOrder
            }
            // 完全に同じ状態なら新しい方を理由の代表にする（表示は変わらない）。
            return lhs.updatedAt < rhs.updatedAt
        }) else {
            let state = LampState.base
            if displayState != state {
                displayState = state
                displaySince = now
            }
            return LampSnapshot(
                state: state,
                count: 0,
                reason: Self.baseReason(),
                since: displaySince,
                sessions: sessionSummaries(at: now),
                activePriority: 0,
                pattern: nil
            )
        }

        let state = winner.state
        let sameStateCount = all.filter { $0.state == state }.count
        if displayState != state {
            displayState = state
            displaySince = now
        }

        // finished は「2回点滅」を新しいイベントごとにやり直す。
        let animationStart = state == .finished ? max(displaySince, winner.updatedAt) : displaySince

        return LampSnapshot(
            state: state,
            count: sameStateCount,
            reason: Self.reason(for: state, count: sameStateCount),
            since: animationStart,
            sessions: sessionSummaries(at: now),
            activePriority: state.priority,
            pattern: winner.pattern
        )
    }

    public func sessionSummaries(at now: Date? = nil) -> [SessionSummary] {
        let date = now ?? clock()
        return sessions.values
            .sorted {
                if $0.state.priority != $1.state.priority {
                    return $0.state.priority > $1.state.priority
                }
                return $0.updatedAt > $1.updatedAt
            }
            .map {
                SessionSummary(
                    sessionID: $0.sessionID,
                    state: $0.state,
                    source: $0.source,
                    channel: $0.channel,
                    expiresIn: $0.remaining(at: date)
                )
            }
    }

    public static func baseReason() -> String {
        return "基本状態"
    }

    public static func reason(for state: LampState, count: Int) -> String {
        switch state {
        case .waitingPermission: return "許可待ち・セッション\(count)件"
        case .error: return "エラー・セッション\(count)件"
        case .waitingInput: return "入力待ち・セッション\(count)件"
        case .finished: return "完了（まもなく基本状態へ）"
        case .idle: return "アイドル（放置）・セッション\(count)件"
        case .timerExpired: return "返答待ち期限切れ・セッション\(count)件"
        case .base: return "基本状態"
        }
    }
}
