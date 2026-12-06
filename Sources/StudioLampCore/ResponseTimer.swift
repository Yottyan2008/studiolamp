import Foundation

// MARK: - 返答待ちタイマー
//
// Claude Code のフック（~/.claude/studiolamp-hook.py）が、セッションが返答を終えた時
// （Stop）に waits.json へ `{cwd, since}` を書き、ユーザーが次の指示を送った時
// （UserPromptSubmit）や終了時（SessionEnd）に消す。アプリはこのファイルを
// events.json と同じ方式（アトミック更新＋ファイル変更イベント）で読み、
// 作業フォルダごとの設定分数を過ぎたセッションを「期限切れ」としてランプと音で知らせる。
//
// waits.json（version 1）:
// {"version":1,"sessions":{"<session_id>":{"cwd":"/path","since":"2026-12-05T18:00:00+09:00"}}}

/// フックが記録した 1 セッション分の「返答待ち」。
public struct ResponseWait: Equatable, Sendable {
    public var sessionID: String
    public var cwd: String
    public var since: Date

    public init(sessionID: String, cwd: String, since: Date) {
        self.sessionID = sessionID
        self.cwd = cwd
        self.since = since
    }
}

public enum WaitsParserError: Error, CustomStringConvertible {
    case invalidVersion(Int)
    case malformedJSON(String)

    public var description: String {
        switch self {
        case .invalidVersion(let v): return "waits.json の未知のバージョンです: \(v)"
        case .malformedJSON(let msg): return "waits.json の構文が不正です: \(msg)"
        }
    }
}

public enum WaitsFileParser {
    private struct Item: Decodable {
        var cwd: String?
        var since: String
    }

    private struct Payload: Decodable {
        var version: Int
        var sessions: [String: Item]
    }

    /// 構文エラー・version 不正は例外（呼び出し側で直前の状態を維持する）。
    /// 日付が読めない項目は個別に捨てる。cwd が無い項目は "/"（＝全体の既定）として扱う。
    public static func parse(data: Data) throws -> [ResponseWait] {
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw WaitsParserError.malformedJSON("\(error)")
        }
        guard payload.version == 1 else { throw WaitsParserError.invalidVersion(payload.version) }
        return payload.sessions.compactMap { id, item in
            guard !id.isEmpty, let since = EventsFileParser.parseDate(item.since) else { return nil }
            let cwd = (item.cwd?.isEmpty == false) ? item.cwd! : "/"
            return ResponseWait(sessionID: id, cwd: cwd, since: since)
        }
        .sorted { $0.since < $1.since }
    }
}

/// UI・status 用の 1 セッション分の評価結果。
public struct ResponseTimerItem: Equatable, Identifiable, Sendable {
    public var id: String { sessionID }
    public var sessionID: String
    public var cwd: String
    /// 表示用のフォルダ名（cwd の最後の要素）。
    public var folderName: String
    /// 効いているフォルダ別設定のパス（無ければ nil＝全体の既定）。
    public var matchedFolder: String?
    public var since: Date
    /// nil はタイマー OFF（全体またはフォルダ設定で無効）。
    public var minutes: Int?
    public var deadline: Date?
    public var remaining: TimeInterval
    public var expired: Bool
    /// 期限切れ通知をユーザーがメニューから止めたか。
    public var dismissed: Bool
}

/// 期限計算と音の鳴らし時の判断。メインスレッドから使う前提（ロックなし）。
public final class ResponseTimerTracker {
    /// これより古い待ちは「放置されたセッション」とみなして通知しない（ターミナルを閉じて
    /// SessionEnd が来なかった場合などに、音が永久に鳴り続けるのを防ぐ）。
    public static let staleLimit: TimeInterval = 12 * 3600

    public private(set) var waits: [ResponseWait] = []
    /// 止めたセッション → 止めた時の since。since が変われば（次の Stop）また通知対象に戻る。
    private var dismissed: [String: Date] = [:]
    private var lastSoundAt: Date?
    private var announced: Set<String> = []

    public init() {}

    public func setWaits(_ newWaits: [ResponseWait]) {
        waits = newWaits
        let current = Dictionary(newWaits.map { ($0.sessionID, $0.since) }, uniquingKeysWith: { a, _ in a })
        dismissed = dismissed.filter { current[$0.key] == $0.value }
        announced = announced.filter { current[$0] != nil }
    }

    public func dismiss(sessionID: String) {
        guard let wait = waits.first(where: { $0.sessionID == sessionID }) else { return }
        dismissed[sessionID] = wait.since
    }

    public func evaluate(now: Date, settings: ResponseTimerSettings) -> [ResponseTimerItem] {
        waits.compactMap { wait in
            guard now.timeIntervalSince(wait.since) < Self.staleLimit else { return nil }
            let minutes = settings.minutes(for: wait.cwd)
            let deadline = minutes.map { wait.since.addingTimeInterval(TimeInterval($0) * 60) }
            let remaining = deadline.map { max(0, $0.timeIntervalSince(now)) } ?? 0
            let expired = deadline.map { now >= $0 } ?? false
            let name = (wait.cwd as NSString).lastPathComponent
            return ResponseTimerItem(
                sessionID: wait.sessionID,
                cwd: wait.cwd,
                folderName: name.isEmpty ? wait.cwd : name,
                matchedFolder: settings.matchingFolder(for: wait.cwd),
                since: wait.since,
                minutes: minutes,
                deadline: deadline,
                remaining: remaining,
                expired: expired,
                dismissed: dismissed[wait.sessionID] == wait.since
            )
        }
    }

    /// ランプ用：通知中（期限切れかつ止めていない）のセッションを `.timer` チャンネルのエントリにする。
    public func lampEntries(items: [ResponseTimerItem], now: Date) -> [SessionEntry] {
        items.filter { $0.expired && !$0.dismissed }.map { item in
            let at = item.deadline ?? now
            return SessionEntry(
                sessionID: item.sessionID,
                state: .timerExpired,
                source: item.folderName,
                startedAt: at,
                updatedAt: at,
                // 解除はフック（waits.json から消える）か「止める」で行う。TTL は固着防止の保険で、
                // 評価のたびに延ばす。
                expiresAt: now.addingTimeInterval(LampState.timerExpired.defaultTTL),
                channel: .timer
            )
        }
    }

    /// 今、音を鳴らすべきか。新たに期限切れになったセッションがあれば即座に、
    /// それ以外は通知中のものがある間 `soundIntervalMinutes` ごとに true を返す。
    public func shouldPlaySound(items: [ResponseTimerItem], now: Date, settings: ResponseTimerSettings) -> Bool {
        let active = Set(items.filter { $0.expired && !$0.dismissed }.map(\.sessionID))
        guard !active.isEmpty else {
            lastSoundAt = nil
            announced = []
            return false
        }
        let newlyExpired = !active.subtracting(announced).isEmpty
        announced = active
        guard settings.soundEnabled else { return false }
        let interval = TimeInterval(settings.soundIntervalMinutes) * 60
        if newlyExpired || lastSoundAt == nil || now.timeIntervalSince(lastSoundAt!) >= interval {
            lastSoundAt = now
            return true
        }
        return false
    }
}
