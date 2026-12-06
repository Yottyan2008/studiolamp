import Foundation

public enum JSONValue: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([String: JSONValue].self) { self = .object(value) }
        else { self = .array(try container.decode([JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

private struct AnyCodingKey: CodingKey, Hashable {
    let stringValue: String
    let intValue: Int?

    init(_ stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(stringValue: String) { self.init(stringValue) }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}

public struct TouchSettings: Codable, Equatable {
    public var enabled: Bool
    public var scrollVariant: String
    public var scrollMomentum: Bool
    public var momentumTau: Double
    public var unknownFields: [String: JSONValue]

    public init(enabled: Bool = true,
                scrollVariant: String = "continuous",
                scrollMomentum: Bool = true,
                momentumTau: Double = 0.30,
                unknownFields: [String: JSONValue] = [:]) {
        self.enabled = enabled
        self.scrollVariant = scrollVariant
        self.scrollMomentum = scrollMomentum
        self.momentumTau = momentumTau
        self.unknownFields = unknownFields
    }

    public func sanitized() -> TouchSettings {
        var copy = self
        if !["continuous", "nophase", "classic"].contains(copy.scrollVariant) {
            copy.scrollVariant = "continuous"
        }
        if !copy.momentumTau.isFinite || copy.momentumTau <= 0 {
            copy.momentumTau = 0.30
        }
        return copy
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: AnyCodingKey("enabled")) ?? true
        scrollVariant = try container.decodeIfPresent(String.self, forKey: AnyCodingKey("scrollVariant")) ?? "continuous"
        scrollMomentum = try container.decodeIfPresent(Bool.self, forKey: AnyCodingKey("scrollMomentum")) ?? true
        momentumTau = try container.decodeIfPresent(Double.self, forKey: AnyCodingKey("momentumTau")) ?? 0.30
        let known = ["enabled", "scrollVariant", "scrollMomentum", "momentumTau"]
        unknownFields = Dictionary(uniqueKeysWithValues: container.allKeys
            .filter { !known.contains($0.stringValue) }
            .compactMap { key in
                (try? container.decode(JSONValue.self, forKey: key)).map { (key.stringValue, $0) }
            })
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AnyCodingKey.self)
        try container.encode(enabled, forKey: AnyCodingKey("enabled"))
        try container.encode(scrollVariant, forKey: AnyCodingKey("scrollVariant"))
        try container.encode(scrollMomentum, forKey: AnyCodingKey("scrollMomentum"))
        try container.encode(momentumTau, forKey: AnyCodingKey("momentumTau"))
        for (key, value) in unknownFields {
            try container.encode(value, forKey: AnyCodingKey(key))
        }
    }
}

/// フォルダ別のタイマー上書き。`enabled=false` でそのフォルダは OFF。
/// `minutes` を省略すると全体の既定分数を使う。
public struct FolderTimerOverride: Codable, Equatable {
    public var enabled: Bool
    public var minutes: Int?

    public init(enabled: Bool = true, minutes: Int? = nil) {
        self.enabled = enabled
        self.minutes = minutes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)
        enabled = (try? container.decodeIfPresent(Bool.self, forKey: AnyCodingKey("enabled"))) ?? true
        minutes = try? container.decodeIfPresent(Int.self, forKey: AnyCodingKey("minutes"))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AnyCodingKey.self)
        try container.encode(enabled, forKey: AnyCodingKey("enabled"))
        try container.encodeIfPresent(minutes, forKey: AnyCodingKey("minutes"))
    }
}

/// 返答待ちタイマーの設定（config.json の `responseTimer`）。
///
/// Claude Code セッションが返答を終えてから（Stop フック）ユーザーが次の指示を
/// 送るまでの時間を測り、`minutes` を過ぎたら音とランプで知らせる。
/// 設定は作業フォルダ単位：全体の既定＋フォルダ別の上書き（最長一致）。
public struct ResponseTimerSettings: Codable, Equatable {
    public static let minuteStep = 5
    public static let minMinutes = 5
    public static let maxMinutes = 120
    public static let defaultMinutesValue = 50
    public static let minSoundInterval = 1
    public static let maxSoundInterval = 60

    public var enabled: Bool
    public var defaultMinutes: Int
    public var soundEnabled: Bool
    /// 期限切れ後、ユーザーが返答するまで音を繰り返す間隔（分）。
    public var soundIntervalMinutes: Int
    /// `/System/Library/Sounds` のシステムサウンド名（拡張子なし）。
    public var soundName: String
    /// キーはフォルダの絶対パス（末尾の / なし）。
    public var folders: [String: FolderTimerOverride]
    public var unknownFields: [String: JSONValue]

    public init(enabled: Bool = true,
                defaultMinutes: Int = ResponseTimerSettings.defaultMinutesValue,
                soundEnabled: Bool = true,
                soundIntervalMinutes: Int = 5,
                soundName: String = "Glass",
                folders: [String: FolderTimerOverride] = [:],
                unknownFields: [String: JSONValue] = [:]) {
        self.enabled = enabled
        self.defaultMinutes = defaultMinutes
        self.soundEnabled = soundEnabled
        self.soundIntervalMinutes = soundIntervalMinutes
        self.soundName = soundName
        self.folders = folders
        self.unknownFields = unknownFields
    }

    private static let knownKeys = ["enabled", "defaultMinutes", "soundEnabled", "soundIntervalMinutes", "soundName", "folders"]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)
        enabled = (try? container.decodeIfPresent(Bool.self, forKey: AnyCodingKey("enabled"))) ?? true
        defaultMinutes = (try? container.decodeIfPresent(Int.self, forKey: AnyCodingKey("defaultMinutes"))) ?? Self.defaultMinutesValue
        soundEnabled = (try? container.decodeIfPresent(Bool.self, forKey: AnyCodingKey("soundEnabled"))) ?? true
        soundIntervalMinutes = (try? container.decodeIfPresent(Int.self, forKey: AnyCodingKey("soundIntervalMinutes"))) ?? 5
        soundName = (try? container.decodeIfPresent(String.self, forKey: AnyCodingKey("soundName"))) ?? "Glass"
        folders = (try? container.decodeIfPresent([String: FolderTimerOverride].self, forKey: AnyCodingKey("folders"))) ?? [:]
        unknownFields = Dictionary(uniqueKeysWithValues: container.allKeys
            .filter { !Self.knownKeys.contains($0.stringValue) }
            .compactMap { key in
                (try? container.decode(JSONValue.self, forKey: key)).map { (key.stringValue, $0) }
            })
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AnyCodingKey.self)
        try container.encode(enabled, forKey: AnyCodingKey("enabled"))
        try container.encode(defaultMinutes, forKey: AnyCodingKey("defaultMinutes"))
        try container.encode(soundEnabled, forKey: AnyCodingKey("soundEnabled"))
        try container.encode(soundIntervalMinutes, forKey: AnyCodingKey("soundIntervalMinutes"))
        try container.encode(soundName, forKey: AnyCodingKey("soundName"))
        try container.encode(folders, forKey: AnyCodingKey("folders"))
        for (key, value) in unknownFields {
            try container.encode(value, forKey: AnyCodingKey(key))
        }
    }

    /// 分数を 5 分単位・5〜120 分に丸める。
    public static func roundMinutes(_ value: Int) -> Int {
        let step = minuteStep
        let rounded = Int((Double(value) / Double(step)).rounded()) * step
        return min(maxMinutes, max(minMinutes, rounded))
    }

    /// フォルダのパスを比較用に正規化する（~ 展開、末尾の / を除去）。
    public static func normalizeFolder(_ path: String) -> String {
        var p = (path as NSString).expandingTildeInPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    public func sanitized() -> ResponseTimerSettings {
        var copy = self
        copy.defaultMinutes = Self.roundMinutes(defaultMinutes)
        copy.soundIntervalMinutes = min(Self.maxSoundInterval, max(Self.minSoundInterval, soundIntervalMinutes))
        if copy.soundName.trimmingCharacters(in: .whitespaces).isEmpty { copy.soundName = "Glass" }
        var cleaned: [String: FolderTimerOverride] = [:]
        for (path, override) in folders {
            let key = Self.normalizeFolder(path)
            guard key.hasPrefix("/") else { continue }
            var o = override
            o.minutes = o.minutes.map(Self.roundMinutes)
            cleaned[key] = o
        }
        copy.folders = cleaned
        return copy
    }

    /// cwd に効くフォルダ設定（最長一致）を返す。サブフォルダにも効く。
    public func matchingFolder(for cwd: String) -> String? {
        let target = Self.normalizeFolder(cwd)
        return folders.keys
            .filter { target == $0 || target.hasPrefix($0 == "/" ? "/" : $0 + "/") }
            .max(by: { $0.count < $1.count })
    }

    /// cwd に対するタイマー分数。nil は OFF（全体 OFF またはフォルダ OFF）。
    public func minutes(for cwd: String) -> Int? {
        guard enabled else { return nil }
        if let folder = matchingFolder(for: cwd), let override = folders[folder] {
            guard override.enabled else { return nil }
            return override.minutes ?? defaultMinutes
        }
        return defaultMinutes
    }
}

/// 設定ファイル（JSON 1 つ）。
///
/// 項目は「基本輝度」と「代表温度の選び方」だけ。設定画面は作らず、
/// プルダウンのスライダーとこのファイルで完結させる。
public struct LampConfig: Codable, Equatable {
    /// 基本状態の輝度。0–255（SMC の輝度スケールに合わせた抽象値）。
    public var baseBrightness: Int
    /// メニューバーに出す代表温度の選び方。
    /// `cpuMax` / `gpuMax` / `socMax` / `ssdMax` / `hottest`
    public var representativeTemperature: String
    public var touch: TouchSettings
    public var responseTimer: ResponseTimerSettings
    public var unknownFields: [String: JSONValue]

    public static let allowedRepresentatives = ["cpuMax", "gpuMax", "socMax", "ssdMax", "hottest"]
    public static let defaultBaseBrightness = 200

    public init(baseBrightness: Int = LampConfig.defaultBaseBrightness,
                representativeTemperature: String = "cpuMax",
                touch: TouchSettings = TouchSettings(),
                responseTimer: ResponseTimerSettings = ResponseTimerSettings(),
                unknownFields: [String: JSONValue] = [:]) {
        self.baseBrightness = baseBrightness
        self.representativeTemperature = representativeTemperature
        self.touch = touch
        self.responseTimer = responseTimer
        self.unknownFields = unknownFields
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)
        baseBrightness = try container.decodeIfPresent(Int.self, forKey: AnyCodingKey("baseBrightness")) ?? LampConfig.defaultBaseBrightness
        representativeTemperature = try container.decodeIfPresent(String.self, forKey: AnyCodingKey("representativeTemperature")) ?? "cpuMax"
        touch = try container.decodeIfPresent(TouchSettings.self, forKey: AnyCodingKey("touch")) ?? TouchSettings()
        // タイマー設定が壊れていても他の設定は生かす。
        responseTimer = (try? container.decodeIfPresent(ResponseTimerSettings.self, forKey: AnyCodingKey("responseTimer"))) ?? ResponseTimerSettings()
        let known = ["baseBrightness", "representativeTemperature", "touch", "responseTimer"]
        unknownFields = Dictionary(uniqueKeysWithValues: container.allKeys
            .filter { !known.contains($0.stringValue) }
            .compactMap { key in
                (try? container.decode(JSONValue.self, forKey: key)).map { (key.stringValue, $0) }
            })
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AnyCodingKey.self)
        try container.encode(baseBrightness, forKey: AnyCodingKey("baseBrightness"))
        try container.encode(representativeTemperature, forKey: AnyCodingKey("representativeTemperature"))
        try container.encode(touch, forKey: AnyCodingKey("touch"))
        try container.encode(responseTimer, forKey: AnyCodingKey("responseTimer"))
        for (key, value) in unknownFields {
            try container.encode(value, forKey: AnyCodingKey(key))
        }
    }

    /// 不正値を丸めた安全な設定を返す。
    public func sanitized() -> LampConfig {
        var copy = self
        copy.baseBrightness = min(255, max(0, baseBrightness))
        if !LampConfig.allowedRepresentatives.contains(copy.representativeTemperature) {
            copy.representativeTemperature = "cpuMax"
        }
        copy.touch = copy.touch.sanitized()
        copy.responseTimer = copy.responseTimer.sanitized()
        return copy
    }

    public var brightnessFraction: Double {
        Double(min(255, max(0, baseBrightness))) / 255.0
    }
}

/// 設定の読み書き。壊れたファイル・権限エラーでも落ちない。
public final class ConfigStore {
    public private(set) var config: LampConfig
    private let fileURL: URL
    private let queue = DispatchQueue(label: "StudioLamp.ConfigStore")

    public init(fileURL: URL = AppPaths.configFile) {
        self.fileURL = fileURL
        self.config = LampConfig()
        load()
    }

    public func load() {
        guard let data = try? Data(contentsOf: fileURL) else {
            config = LampConfig()
            return
        }
        if let decoded = try? JSONDecoder().decode(LampConfig.self, from: data) {
            config = decoded.sanitized()
        } else {
            config = LampConfig()
        }
    }

    /// 設定を更新して保存する。保存は失敗してもメモリ上の値は更新する。
    public func update(persist: Bool = true, _ mutate: (inout LampConfig) -> Void) {
        var next = config
        mutate(&next)
        config = next.sanitized()
        if persist { save() }
    }

    /// 初回起動時に既定値のファイルを作る。
    public func ensureFileExists() {
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            save()
        }
    }

    public func save() {
        let snapshot = config
        let url = fileURL
        queue.async {
            do {
                try AppPaths.ensureAppSupportDirectory()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {
                // 設定が保存できなくてもアプリは動かす（次回起動時に既定値）。
                FileHandle.standardError.write(Data("StudioLamp: 設定の保存に失敗: \(error)\n".utf8))
            }
        }
    }
}
