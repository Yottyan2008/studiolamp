import Foundation

// MARK: - パターンモード・波形定義

public enum PatternMode: String, Codable, CaseIterable, Sendable {
    case pulse
    case blink
    case steady
}

public enum PulseCurve: String, Codable, CaseIterable, Sendable {
    case sine
    case triangle
    case square
    case asym
    /// 心拍のような二段の鼓動（ドクン・ドクン → 休み）。返答待ちの期限切れ用。
    /// 既存のどのパターン（単峰のパルス、角ばった点滅、常時点灯）とも見分けられる形にしている。
    case heartbeat
}

/// 単一状態の点灯パターン設定。
public struct PatternConfig: Codable, Equatable, Sendable {
    public var mode: PatternMode

    // pulse 用パラメータ
    public var periodSec: Double?
    public var curve: PulseCurve?
    public var minLevel: Double?
    public var attackRatio: Double?

    // blink 用パラメータ
    public var count: Int?
    public var onSec: Double?
    public var offSec: Double?
    public var pauseSec: Double?
    public var repeatBlink: Bool?

    enum CodingKeys: String, CodingKey {
        case mode
        case periodSec
        case curve
        case minLevel
        case attackRatio
        case count
        case onSec
        case offSec
        case pauseSec
        case repeatBlink = "repeat"
    }

    public init(mode: PatternMode,
                periodSec: Double? = nil,
                curve: PulseCurve? = nil,
                minLevel: Double? = nil,
                attackRatio: Double? = nil,
                count: Int? = nil,
                onSec: Double? = nil,
                offSec: Double? = nil,
                pauseSec: Double? = nil,
                repeatBlink: Bool? = nil) {
        self.mode = mode
        self.periodSec = periodSec
        self.curve = curve
        self.minLevel = minLevel
        self.attackRatio = attackRatio
        self.count = count
        self.onSec = onSec
        self.offSec = offSec
        self.pauseSec = pauseSec
        self.repeatBlink = repeatBlink
    }

    /// パラメータが妥当範囲に収まっているか検証する。
    public var isValid: Bool {
        switch mode {
        case .steady:
            return true

        case .pulse:
            guard let period = periodSec, period >= 0.1, period <= 60.0 else { return false }
            guard let _ = curve else { return false }
            if let minL = minLevel {
                guard minL >= 0.0, minL <= 1.0 else { return false }
            }
            if let atk = attackRatio {
                guard atk >= 0.05, atk <= 0.5 else { return false }
            }
            return true

        case .blink:
            guard let cnt = count, cnt >= 1, cnt <= 10 else { return false }
            guard let on = onSec, on >= 0.02, on <= 10.0 else { return false }
            guard let off = offSec, off >= 0.02, off <= 10.0 else { return false }
            guard let pause = pauseSec, pause >= 0.0, pause <= 60.0 else { return false }
            guard repeatBlink != nil else { return false }
            return true
        }
    }

    /// 経過時間から波形値（0…1）を計算する。
    public func waveform(elapsed: TimeInterval) -> Double {
        let t = max(0, elapsed)

        switch mode {
        case .steady:
            return 1.0

        case .pulse:
            let period = periodSec ?? 1.0
            guard period > 0 else { return 1.0 }
            let c = curve ?? .sine
            let minL = min(1.0, max(0.0, minLevel ?? 0.0))
            let phase = t.truncatingRemainder(dividingBy: period) / period

            let raw: Double
            switch c {
            case .sine:
                raw = 0.5 - 0.5 * cos(2.0 * Double.pi * phase)
            case .triangle:
                raw = phase < 0.5 ? (phase * 2.0) : (2.0 - phase * 2.0)
            case .square:
                raw = phase < 0.5 ? 1.0 : 0.0
            case .asym:
                // attackRatio（既定 0.2）で周期を分割する非対称パルス。
                // 立ち上がりは smoothstep で速く（ただし瞬間点灯ではない短いフェード）、
                // 減衰は残りの区間を使った smoothstep で緩やかに落とす。
                // phase=attack で 1.0、phase=0 と周期境界で 0.0 となり連続。
                let a = attackRatio ?? 0.2
                let attack = (a > 0.0 && a < 1.0) ? a : 0.2
                if phase < attack {
                    let x = phase / attack
                    raw = x * x * (3.0 - 2.0 * x)
                } else {
                    let x = (phase - attack) / (1.0 - attack)
                    let fall = x * x * (3.0 - 2.0 * x)
                    raw = 1.0 - fall
                }
            case .heartbeat:
                raw = PatternConfig.heartbeat(phase: phase)
            }
            let clamped = min(1.0, max(0.0, raw))
            return minL + (1.0 - minL) * clamped

        case .blink:
            let cnt = count ?? 1
            let on = onSec ?? 0.15
            let off = offSec ?? 0.15
            let pause = pauseSec ?? 0.0
            let rep = repeatBlink ?? false

            let blinkDuration = on + off
            let totalBlinksDuration = Double(cnt) * blinkDuration

            if !rep {
                // repeat=false は開始直後に 1 組だけ出して残りは steady（finished の挙動）
                if t < totalBlinksDuration {
                    let phase = t.truncatingRemainder(dividingBy: blinkDuration)
                    return phase < on ? 1.0 : 0.0
                } else {
                    return 1.0
                }
            } else {
                let cycle = totalBlinksDuration + pause
                guard cycle > 0 else { return 1.0 }
                let phase = t.truncatingRemainder(dividingBy: cycle)
                if phase < totalBlinksDuration {
                    let blinkPhase = phase.truncatingRemainder(dividingBy: blinkDuration)
                    return blinkPhase < on ? 1.0 : 0.0
                } else {
                    return 0.0
                }
            }
        }
    }
}

extension PatternConfig {
    /// heartbeat の 1 周期分の波形。周期の先頭に滑らかな山を 2 つ（1 つ目 1.0、2 つ目 0.7）置き、
    /// 残り（約 6 割）は消灯で休む。山は sin² なので点灯・消灯ともにフェードが入る。
    static func heartbeat(phase: Double) -> Double {
        func bump(start: Double, width: Double, amplitude: Double) -> Double {
            guard phase >= start, phase < start + width else { return 0 }
            let s = sin(Double.pi * (phase - start) / width)
            return amplitude * s * s
        }
        return max(bump(start: 0.0, width: 0.16, amplitude: 1.0),
                   bump(start: 0.22, width: 0.16, amplitude: 0.7))
    }

    init?(payload: PatternConfigPayload) {
        guard let mode = PatternMode(rawValue: payload.mode) else { return nil }
        let config = PatternConfig(
            mode: mode,
            periodSec: payload.periodSec,
            curve: payload.curve.flatMap(PulseCurve.init(rawValue:)),
            minLevel: payload.minLevel,
            attackRatio: payload.attackRatio,
            count: payload.count,
            onSec: payload.onSec,
            offSec: payload.offSec,
            pauseSec: payload.pauseSec,
            repeatBlink: payload.repeatBlink
        )
        guard config.isValid else { return nil }
        self = config
    }
}

// MARK: - 状態ごとのパターン対応表

public struct PatternTable: Equatable, Sendable {
    public var waitingPermission: PatternConfig
    public var waitingInput: PatternConfig
    public var error: PatternConfig
    public var finished: PatternConfig
    public var idle: PatternConfig
    public var base: PatternConfig
    public var timerExpired: PatternConfig

    /// 返答待ち期限切れの組み込み既定（周期 1.6 秒の heartbeat）。
    public static let defaultTimerExpired = PatternConfig(mode: .pulse, periodSec: 1.6, curve: .heartbeat, minLevel: 0.0)

    /// ハードコードされた現行の見た目を 100% 完全再現する既定値。
    public static let `default` = PatternTable(
        waitingPermission: PatternConfig(mode: .pulse, periodSec: 1.0, curve: .sine, minLevel: 0.0),
        waitingInput: PatternConfig(mode: .pulse, periodSec: 4.0, curve: .sine, minLevel: 0.0),
        error: PatternConfig(mode: .blink, count: 3, onSec: 0.15, offSec: 0.25, pauseSec: 1.2, repeatBlink: true),
        finished: PatternConfig(mode: .blink, count: 2, onSec: 0.15, offSec: 0.05, pauseSec: 0.0, repeatBlink: false),
        idle: PatternConfig(mode: .pulse, periodSec: 5.0, curve: .asym, minLevel: 0.0, attackRatio: 0.2),
        base: PatternConfig(mode: .steady),
        timerExpired: PatternTable.defaultTimerExpired
    )

    public init(waitingPermission: PatternConfig,
                waitingInput: PatternConfig,
                error: PatternConfig,
                finished: PatternConfig,
                idle: PatternConfig,
                base: PatternConfig,
                timerExpired: PatternConfig = PatternTable.defaultTimerExpired) {
        self.waitingPermission = waitingPermission
        self.waitingInput = waitingInput
        self.error = error
        self.finished = finished
        self.idle = idle
        self.base = base
        self.timerExpired = timerExpired
    }

    public func config(for state: LampState) -> PatternConfig {
        switch state {
        case .waitingPermission: return waitingPermission
        case .waitingInput: return waitingInput
        case .error: return error
        case .finished: return finished
        case .idle: return idle
        case .base: return base
        case .timerExpired: return timerExpired
        }
    }
}

// MARK: - patterns.json パーサー

public enum PatternsParserError: Error, CustomStringConvertible {
    case invalidVersion(Int)
    case malformedJSON(String)

    public var description: String {
        switch self {
        case .invalidVersion(let v):
            return "patterns.json の未知のバージョンです: \(v)"
        case .malformedJSON(let msg):
            return "patterns.json の構文が不正です: \(msg)"
        }
    }
}

public struct PatternConfigPayload: Decodable {
    public var mode: String
    public var periodSec: Double?
    public var curve: String?
    public var minLevel: Double?
    public var attackRatio: Double?
    public var count: Int?
    public var onSec: Double?
    public var offSec: Double?
    public var pauseSec: Double?
    public var repeatBlink: Bool?

    enum CodingKeys: String, CodingKey {
        case mode
        case periodSec
        case curve
        case minLevel
        case attackRatio
        case count
        case onSec
        case offSec
        case pauseSec
        case repeatBlink = "repeat"
    }
}

public struct PatternsFilePayload: Decodable {
    public var version: Int
    public var patterns: [String: PatternConfigPayload]
}

public enum PatternsFileParser {
    /// patterns.json のデータを解析し、PatternTable を返す。
    /// 範囲外・構文不正の項目は個別状態ごとに既定値にフォールバックする。
    public static func parse(data: Data) throws -> PatternTable {
        let payload: PatternsFilePayload
        do {
            payload = try JSONDecoder().decode(PatternsFilePayload.self, from: data)
        } catch {
            throw PatternsParserError.malformedJSON("\(error)")
        }

        guard payload.version == 1 else {
            throw PatternsParserError.invalidVersion(payload.version)
        }

        func resolve(key: String, state: LampState) -> PatternConfig {
            guard let item = payload.patterns[key] else {
                return PatternTable.default.config(for: state)
            }
            guard PatternMode(rawValue: item.mode) != nil else {
                return PatternTable.default.config(for: state)
            }

            guard let config = PatternConfig(payload: item) else {
                return PatternTable.default.config(for: state)
            }
            return config
        }

        return PatternTable(
            waitingPermission: resolve(key: "waiting_permission", state: .waitingPermission),
            waitingInput: resolve(key: "waiting_input", state: .waitingInput),
            error: resolve(key: "error", state: .error),
            finished: resolve(key: "finished", state: .finished),
            idle: resolve(key: "idle", state: .idle),
            base: resolve(key: "base", state: .base),
            timerExpired: resolve(key: "timer_expired", state: .timerExpired)
        )
    }
}
