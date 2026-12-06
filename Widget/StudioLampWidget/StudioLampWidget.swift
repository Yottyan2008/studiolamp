import WidgetKit
import SwiftUI

// MARK: - StudioLamp ウィジェット（返答待ちタイマー）
//
// 本体（StudioLamp.app）が App Group コンテナに書く widget.json を読んで表示する。
// ギャラリーのプレビュー（placeholder / snapshot）だけは見本データを使う。
// 表示仕様:
//   小 = 上に待ち件数、下に期限が最も近いフォルダの残り時間
//   中 = 期限が近い順に最大 4 件
// 残り時間は Text(timerInterval:) で OS が進めるため、毎分の再読み込みはしない。

struct TimerWidgetItem: Identifiable, Hashable {
    var id: String { folderName + "\(deadline.timeIntervalSince1970)" }
    var folderName: String
    var deadline: Date
    var dismissed: Bool
}

struct TimerWidgetEntry: TimelineEntry {
    let date: Date
    /// 期限が近い順。
    let items: [TimerWidgetItem]
    /// アプリが終了していれば false（「StudioLamp 停止中」を出す）。
    let appRunning: Bool
    /// アプリが停止中を書けずに落ちた疑い（書き出し時刻が古い）。
    var unresponsive: Bool = false
    /// 共有データを読めなかった時の理由（データ受け渡しの診断用）。
    var problem: String? = nil

    func isExpired(_ item: TimerWidgetItem) -> Bool { date >= item.deadline }
}

struct TimerProvider: TimelineProvider {
    func placeholder(in context: Context) -> TimerWidgetEntry {
        Self.sample(now: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (TimerWidgetEntry) -> Void) {
        completion(context.isPreview ? Self.sample(now: Date()) : Self.load(now: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TimerWidgetEntry>) -> Void) {
        let now = Date()
        let base = Self.load(now: now)
        // 期限の瞬間に「期限切れ」表示へ切り替わるよう、各期限のエントリを先に予約しておく。
        var entries = [base]
        for deadline in base.items.map(\.deadline).filter({ $0 > now }).sorted() {
            entries.append(TimerWidgetEntry(date: deadline, items: base.items, appRunning: base.appRunning))
        }
        // 更新は本体が状態の変化時に頼む（WidgetCenter.reloadTimelines）。それとは別に、本体が
        // 落ちた場合に気づけるよう 60 分ごとに読み直す（1 日 24 回で予算の範囲内）。
        // 読めなかった時は 15 分後に読み直す。
        let policy: TimelineReloadPolicy = .after(now.addingTimeInterval(base.problem == nil ? 60 * 60 : 15 * 60))
        completion(Timeline(entries: entries, policy: policy))
    }

    // MARK: 共有データ（本体の WidgetSharing と同じ値・形式）

    /// App Group ID（<Team ID>.local.studiolamp）。build.sh が Info.plist の StudioLampAppGroup に書き込む。
    static let appGroupID = Bundle.main.object(forInfoDictionaryKey: "StudioLampAppGroup") as? String
    static let fileName = "widget.json"
    /// 本体は 1 分ごとに書き出し時刻を更新する。これより古ければ応答なしとみなす。
    static let staleAfter: TimeInterval = 5 * 60

    private struct Payload: Decodable {
        struct Item: Decodable {
            var folderName: String
            var deadline: String
            var dismissed: Bool
        }
        var version: Int
        var generatedAt: String?
        var appRunning: Bool
        var items: [Item]
    }

    static func load(now: Date) -> TimerWidgetEntry {
        func failed(_ reason: String) -> TimerWidgetEntry {
            TimerWidgetEntry(date: now, items: [], appRunning: true, problem: reason)
        }
        guard let appGroupID, !appGroupID.isEmpty,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
            return failed("App Group を開けません")
        }
        let url = container.appendingPathComponent(fileName)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                return failed("共有データなし（アプリ未起動？）")
            }
            return failed("読めません（\(error.domain) \(error.code)）")
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data), payload.version == 1 else {
            return failed("共有データの形式が不正")
        }
        // 本体は小数秒付き（LampProtocol.isoString）で書く。念のため小数秒なしも読む。
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        let items = payload.items.compactMap { item -> TimerWidgetItem? in
            guard let deadline = withFraction.date(from: item.deadline) ?? plain.date(from: item.deadline) else { return nil }
            return TimerWidgetItem(folderName: item.folderName, deadline: deadline, dismissed: item.dismissed)
        }
        .sorted { $0.deadline < $1.deadline }
        if payload.appRunning,
           let generated = payload.generatedAt.flatMap({ withFraction.date(from: $0) ?? plain.date(from: $0) }),
           now.timeIntervalSince(generated) > staleAfter {
            return TimerWidgetEntry(date: now, items: [], appRunning: false, unresponsive: true)
        }
        return TimerWidgetEntry(date: now, items: items, appRunning: payload.appRunning)
    }

    /// ギャラリーのプレビュー用の見本データ。
    static func sample(now: Date) -> TimerWidgetEntry {
        TimerWidgetEntry(
            date: now,
            items: [
                TimerWidgetItem(folderName: "my-app", deadline: now.addingTimeInterval(2 * 60), dismissed: false),
                TimerWidgetItem(folderName: "website", deadline: now.addingTimeInterval(18 * 60), dismissed: false),
                TimerWidgetItem(folderName: "notes", deadline: now.addingTimeInterval(41 * 60), dismissed: false),
            ],
            appRunning: true
        )
    }
}

// MARK: - 表示

private let expiredColor = Color.pink

struct TimerWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: TimerWidgetEntry

    var body: some View {
        Group {
            if let problem = entry.problem {
                message(problem, symbol: "exclamationmark.triangle")
            } else if !entry.appRunning {
                message(entry.unresponsive ? "StudioLamp 応答なし" : "StudioLamp 停止中",
                        symbol: entry.unresponsive ? "exclamationmark.circle" : "pause.circle")
            } else if entry.items.isEmpty {
                message("返答待ちなし", symbol: "checkmark.circle")
            } else if family == .systemSmall {
                small
            } else {
                medium
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private func message(_ text: String, symbol: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.secondary)
            Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("返答待ち", systemImage: "hourglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("\(entry.items.count)件")
                .font(.system(size: 34, weight: .semibold, design: .rounded))
            Spacer(minLength: 0)
            if let first = entry.items.first {
                Text(first.folderName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                remainingText(first)
                    .font(.system(.title3, design: .monospaced))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var medium: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("返答待ちタイマー", systemImage: "hourglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(entry.items.count)件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(entry.items.prefix(4)) { item in
                HStack {
                    Circle()
                        .fill(dotColor(item))
                        .frame(width: 7, height: 7)
                    Text(item.folderName)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    remainingText(item)
                        .font(.system(.callout, design: .monospaced))
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func remainingText(_ item: TimerWidgetItem) -> some View {
        if entry.isExpired(item) {
            Text(item.dismissed ? "期限切れ（停止）" : "期限切れ")
                .foregroundStyle(item.dismissed ? Color.secondary : expiredColor)
        } else {
            Text(timerInterval: entry.date...item.deadline, countsDown: true)
                .multilineTextAlignment(.trailing)
        }
    }

    private func dotColor(_ item: TimerWidgetItem) -> Color {
        if entry.isExpired(item) { return item.dismissed ? .secondary : expiredColor }
        return item.deadline.timeIntervalSince(entry.date) < 600 ? .orange : .secondary
    }
}

// MARK: - ウィジェット定義

struct ResponseTimerWidget: Widget {
    static let kind = "ResponseTimer"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: TimerProvider()) { entry in
            TimerWidgetView(entry: entry)
        }
        .configurationDisplayName("返答待ちタイマー")
        .description("Claude Code の返答待ちセッションと、期限までの残り時間を表示します。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct StudioLampWidgetBundle: WidgetBundle {
    var body: some Widget {
        ResponseTimerWidget()
    }
}
