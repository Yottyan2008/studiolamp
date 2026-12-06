import Foundation

/// アプリが使うファイルの場所。
///
/// すべて `~/Library/Application Support/StudioLamp/` 配下に置く。
/// セッションIDやイベント履歴はここへは書かない（メモリ上のみ）。
public enum AppPaths {
    public static let appSupportFolderName = "StudioLamp"
    public static let configFileName = "config.json"
    public static let socketFileName = "lamp.sock"
    public static let eventsFileName = "events.json"
    public static let patternsFileName = "patterns.json"
    public static let waitsFileName = "waits.json"

    public static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(appSupportFolderName, isDirectory: true)
    }

    public static var configFile: URL {
        appSupportDirectory.appendingPathComponent(configFileName)
    }

    public static var eventsFile: URL {
        if let override = ProcessInfo.processInfo.environment["STUDIOLAMP_EVENTS_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return appSupportDirectory.appendingPathComponent(eventsFileName)
    }

    /// 返答待ちタイマーの入力（フックが書き、アプリは読むだけ）。
    public static var waitsFile: URL {
        if let override = ProcessInfo.processInfo.environment["STUDIOLAMP_WAITS_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return appSupportDirectory.appendingPathComponent(waitsFileName)
    }

    public static var patternsFile: URL {
        if let override = ProcessInfo.processInfo.environment["STUDIOLAMP_PATTERNS_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return appSupportDirectory.appendingPathComponent(patternsFileName)
    }

    /// Unix ソケットのパス。AF_UNIX の上限（104 バイト）に収まることを前提にする。
    /// テスト等で隔離したい場合のみ環境変数 `STUDIOLAMP_SOCKET` で上書きできる。
    public static var socketFile: URL {
        if let override = ProcessInfo.processInfo.environment["STUDIOLAMP_SOCKET"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return appSupportDirectory.appendingPathComponent(socketFileName)
    }

    /// ディレクトリが無ければ作る。パーミッションは 0700。
    @discardableResult
    public static func ensureAppSupportDirectory() throws -> URL {
        let dir = appSupportDirectory
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }
}
