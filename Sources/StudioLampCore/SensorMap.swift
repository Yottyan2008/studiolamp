import Foundation

// MARK: - センサー定義

public struct SensorValue: Equatable, Sendable {
    public var label: String
    public var key: String
    public var value: Double
}

public struct FanValue: Equatable, Sendable {
    public var index: Int
    public var rpm: Double
    public var minRPM: Double?
    public var maxRPM: Double?
}

public struct SensorSnapshot: Equatable, Sendable {
    public var cpu: Double?
    public var gpu: Double?
    public var soc: Double?
    public var ssd: Double?
    public var cpuDetails: [SensorValue] = []
    public var gpuDetails: [SensorValue] = []
    public var socDetails: [SensorValue] = []
    public var fans: [FanValue] = []
    public var updatedAt: Date?
    public var errorText: String?

    public static let empty = SensorSnapshot()

    /// 代表温度。`mode` は config の `representativeTemperature`。
    public func representative(_ mode: String) -> Double? {
        switch mode {
        case "gpuMax": return gpu
        case "socMax": return soc
        case "ssdMax": return ssd
        case "hottest":
            return [cpu, gpu, soc].compactMap { $0 }.max()
        default: return cpu
        }
    }

    public var isAvailable: Bool { errorText == nil }
}

public enum SensorFormat {
    /// 温度表示。読めない場合は「—」。
    public static func temperature(_ value: Double?) -> String {
        guard let value = value, value.isFinite else { return "—" }
        return String(format: "%.0f°", value)
    }

    public static func rpm(_ value: Double?) -> String {
        guard let value = value, value.isFinite else { return "—" }
        return String(format: "%.0f rpm", value)
    }
}

// MARK: - キー対応表（Mac16,9 / M4 Max 専用）

/// 実機（Mac16,9・macOS 27.2）の 2026-11-07 読み取りダンプと、
/// 負荷をかけた実測（CPU 8 スレッド / 単一コア / GPU）から決めた対応表。
///
/// - `Tp*` は温度ではなく電力系の値だったため使わない。
/// - `Tg*` は GPU 系、`TH0*` は NAND（HID の "NAND CH0 temp" と一致）。
/// - CPU は負荷で最も反応した `TVD0` と、クラスタ系の `TPD*` / `TRD*` / `Te*` の最大。
/// 他機種には対応していない。
public enum SensorMap {
    public struct Group: Sendable {
        public let id: String
        public let label: String
        public let keys: [String]
    }

    public static let cpuGroups: [Group] = [
        Group(id: "cpu_tvd", label: "CPU die (TVD)", keys: ["TVD0", "TCMb"]),
        Group(id: "cpu_tpd", label: "CPU P (TPD)", keys: [
            "TPD0", "TPD1", "TPD2", "TPD3", "TPD4", "TPD5", "TPD6", "TPD7", "TPD8", "TPD9",
            "TPDX", "TPDa", "TPDb", "TPDc", "TPDd", "TPDe", "TPDf"
        ]),
        Group(id: "cpu_trd", label: "CPU R (TRD)", keys: [
            "TRD0", "TRD1", "TRD2", "TRD3", "TRD4", "TRD5", "TRD6", "TRD7", "TRD8", "TRD9",
            "TRDX", "TRDa", "TRDb", "TRDc", "TRDd", "TRDe", "TRDf"
        ]),
        Group(id: "cpu_te", label: "CPU E (Te)", keys: [
            "Te04", "Te05", "Te06", "Te0R", "Te0S", "Te0T", "Tex0", "Tex1", "Tex2", "Tex3"
        ])
    ]

    public static let gpuGroups: [Group] = [
        Group(id: "gpu_tg", label: "GPU (Tg)", keys: [
            "Tg04", "Tg05", "Tg0K", "Tg0L", "Tg0R", "Tg0S", "Tg0X", "Tg0Y", "Tg0d", "Tg0e",
            "Tg0j", "Tg0k", "Tg0y", "Tg0z", "Tg1E", "Tg1F", "Tg1U", "Tg1V", "Tg1c", "Tg1d",
            "Tg1k", "Tg1l", "Tg21", "Tg22", "Tg2H", "Tg2I", "Tg2P", "Tg2Q", "Tg2X", "Tg2Y",
            "Tg2f", "Tg2g", "Tg2n", "Tg2o", "Tg33", "Tg34", "Tg3J", "Tg3K", "Tg3Z", "Tg3a",
            "Tg3h", "Tg3i", "Tg3p", "Tg3q"
        ])
    ]

    public static let socGroups: [Group] = [
        Group(id: "soc_ts", label: "SoC (Ts)", keys: [
            "Ts00", "Ts01", "Ts02", "Ts04", "Ts05", "Ts06", "Ts08", "Ts09", "Ts0A", "Ts0C",
            "Ts0D", "Ts0E", "Ts0G", "Ts0H", "Ts0I", "Ts0K", "Ts0L", "Ts0M", "Ts0O", "Ts0Q",
            "Ts0R", "Ts0T", "Ts0U", "Ts0W", "Ts0d", "Ts0e", "Ts0f", "Ts0g", "Ts0h", "Ts0i",
            "Tsx0", "Tsx1"
        ])
    ]

    /// SSD（NAND）。HID の "NAND CH0 temp" とほぼ一致することを確認済み。
    public static let ssdKeys = ["TH0x", "TH0a", "TH0b"]

    /// ファン回転数。F0Ac / F1Ac … を FNum の数だけ読む。
    public static let maxFans = 6
    public static let fanCountKey = "FNum"

    /// 温度として妥当な範囲。これを外れる値は「読めない」扱い。
    public static let temperatureValidRange: ClosedRange<Double> = 0.1...150
}
