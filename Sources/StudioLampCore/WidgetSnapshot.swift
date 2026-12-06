import Foundation

// MARK: - ウィジェット用スナップショット
//
// 本体（非サンドボックス）が計算済みの返答待ちタイマーを JSON に書き出し、
// サンドボックス化されたウィジェット拡張がそれを読む。置き場所は Team ID 前置きの
// App Group コンテナ。
// 渡すのは表示に必要な最小限（フォルダ名・期限・停止したか）だけで、セッション ID や
// フルパスは渡さない。タイマー OFF のセッションは載せない。
//
// widget.json（version 1）:
// {"version":1,"generatedAt":"…","appRunning":true,
//  "items":[{"folderName":"proj","deadline":"2026-12-05T19:00:00+09:00","dismissed":false}]}

public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public struct Item: Codable, Equatable, Sendable {
        public var folderName: String
        public var deadline: String
        public var dismissed: Bool
    }

    public var version: Int = 1
    public var generatedAt: String
    public var appRunning: Bool
    /// 期限が近い順。
    public var items: [Item]

    /// 書き出し時刻を除いた中身が同じか（無駄な書き込み・再読み込みを避ける）。
    public func sameContent(as other: WidgetSnapshot) -> Bool {
        appRunning == other.appRunning && items == other.items
    }

    public static func make(items: [ResponseTimerItem], appRunning: Bool, now: Date = Date()) -> WidgetSnapshot {
        let visible = items
            .filter { $0.deadline != nil }
            .sorted { $0.deadline! < $1.deadline! }
            .map { Item(folderName: $0.folderName,
                        deadline: LampProtocol.isoString($0.deadline) ?? "",
                        dismissed: $0.dismissed) }
        return WidgetSnapshot(generatedAt: LampProtocol.isoString(now) ?? "",
                              appRunning: appRunning,
                              items: appRunning ? visible : [])
    }
}

public enum WidgetSharing {
    /// 本体とウィジェットの両 entitlement に書く App Group（Team ID 前置き＝macOS 方式）。
    /// App Group ID（<Team ID>.local.studiolamp）。build.sh が Info.plist の StudioLampAppGroup に書き込む。
    /// 未設定（Team ID なしの ad-hoc ビルド）ならウィジェットへの書き出しは行わない。
    public static var appGroupID: String? {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "StudioLampAppGroup") as? String, !id.isEmpty else { return nil }
        return id
    }
    public static let fileName = "widget.json"
    /// WidgetKit の kind（ウィジェット側の定義と一致させる）。
    public static let widgetKind = "ResponseTimer"

    /// 書き出し先。テストでは環境変数 `STUDIOLAMP_WIDGET_FILE` で差し替える。
    /// コンテナは必ず API 経由で取得する（手で mkdir したパスは保護で弾かれる）。
    public static var fileURL: URL? {
        if let override = ProcessInfo.processInfo.environment["STUDIOLAMP_WIDGET_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        guard let appGroupID else { return nil }
        return FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(fileName)
    }

    /// アトミックに書く。失敗は戻り値で返す（ウィジェットが無くても本体は止めない）。
    @discardableResult
    public static func write(_ snapshot: WidgetSnapshot, to url: URL? = WidgetSharing.fileURL) -> Error? {
        guard let url = url else { return CocoaError(.fileNoSuchFile) }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(snapshot).write(to: url, options: .atomic)
            return nil
        } catch {
            return error
        }
    }
}
