import Foundation

/// バックエンドへ渡す 1 フレーム分の要求。
///
/// 上層（状態機械）は「実際の出力輝度 0…1」とパターンだけを要求し、
/// 実際の点灯方法はバックエンドが決める。
public struct LampFrame: Equatable, Sendable {
    public var brightness: Double     // 0…1（波形 × 基本輝度）
    public var state: LampState
    public var pattern: LampPattern
    public var timestamp: Date

    public init(brightness: Double, state: LampState, pattern: LampPattern, timestamp: Date = Date()) {
        self.brightness = min(1, max(0, brightness))
        self.state = state
        self.pattern = pattern
        self.timestamp = timestamp
    }
}

/// 差し替え式の LED バックエンド。
public protocol LEDBackend: AnyObject {
    var name: String { get }
    /// 補足説明（プルダウンに出す）。不要なら nil。
    var note: String? { get }
    /// 画面に出せる輝度（モックのみ）。実機バックエンドは nil を返す想定。
    var displayBrightness: Double? { get }
    /// 制御開始時に一度呼ばれる。実機はここで power オン＋基本輝度を送る。
    func begin(baseBrightness: Double)
    func apply(_ frame: LampFrame)
    func shutdown()
}

public extension LEDBackend {
    var note: String? { nil }
    func begin(baseBrightness: Double) {}
}

/// 画面上のダミーランプ。プルダウンのランプ表示とメニューバーアイコンに反映する。
public final class MockLEDBackend: LEDBackend {
    public let name = "mock"
    public private(set) var lastFrame: LampFrame?

    public init() {}

    public var displayBrightness: Double? {
        lastFrame?.brightness
    }

    public func apply(_ frame: LampFrame) {
        lastFrame = frame
    }

    public func shutdown() {
        lastFrame = LampFrame(brightness: 0, state: .base, pattern: .steady)
    }
}

/// 何もしないバックエンド（状態機械だけを動かしたいとき）。
public final class ReadOnlyLEDBackend: LEDBackend {
    public let name = "readonly"
    public private(set) var appliedCount: Int = 0

    public init() {}

    public var displayBrightness: Double? { nil }

    public func apply(_ frame: LampFrame) {
        appliedCount += 1
    }

    public func shutdown() {}
}

/// 実機バックエンド。特権ヘルパーの Unix ソケットへ 1 行 JSON を送る。
///
/// - 接続できない／途中で切れた場合は自動で mock にフォールバックする。
/// - 5 秒おきに再接続を試し、成功したら実機へ戻る。
/// - 終了時は `restore` を送ってから接続を閉じる。
public final class RealLEDBackend: LEDBackend {
    public let socketPath: String
    private let fallback = MockLEDBackend()
    private var connection: HelperConnection?
    private var fallbackActive = true
    private var lastConnectAttempt = Date.distantPast
    private var sentPowerOn = false
    private let retryInterval: TimeInterval = 5

    public init(socketPath: String = HelperPaths.socketPath) {
        self.socketPath = socketPath
    }

    deinit {
        connection?.close()
    }

    public var name: String {
        fallbackActive ? "mock" : "real"
    }

    public var note: String? {
        fallbackActive
            ? "ヘルパー未接続のためモックで表示中"
            : "ヘルパー経由で実機 LED を操作中"
    }

    public var displayBrightness: Double? {
        // フォールバック中はモックとして振る舞う（画面のランプも動かす）。
        fallbackActive ? fallback.displayBrightness : nil
    }

    public func begin(baseBrightness: Double) {
        guard ensureConnection() else { return }
        send(.power(true))
        let value = Self.scaled(baseBrightness)
        send(.setBrightness(value))
        sentPowerOn = true
    }

    public func apply(_ frame: LampFrame) {
        guard ensureConnection(), let connection = connection else {
            fallback.apply(frame)
            return
        }

        if !sentPowerOn {
            do {
                let response = try connection.send(.power(true))
                guard response.ok else { throw HelperClientError.invalidResponse }
                sentPowerOn = true
            } catch {
                handleFailure(error)
                fallback.apply(frame)
                return
            }
        }

        let value = Self.scaled(frame.brightness)
        do {
            let response = try connection.send(.setBrightness(value))
            guard response.ok else { throw HelperClientError.invalidResponse }
        } catch {
            handleFailure(error)
            fallback.apply(frame)
        }
    }

    public func shutdown() {
        if let connection = connection {
            _ = try? connection.send(.restore)
            connection.close()
        }
        connection = nil
        fallback.shutdown()
    }

    // MARK: 内部

    /// 0…1 → 0…65535（`LSLB` の ui16 スケール）。
    public static func scaled(_ fraction: Double) -> UInt16 {
        let clamped = min(1, max(0, fraction))
        return UInt16((clamped * 65535).rounded())
    }

    private func send(_ command: HelperCommand) {
        guard let connection = connection else { return }
        do {
            let response = try connection.send(command)
            guard response.ok else { throw HelperClientError.invalidResponse }
        } catch {
            handleFailure(error)
        }
    }

    /// 接続が無ければ（5秒おきに）作り直す。成功したら true。
    private func ensureConnection() -> Bool {
        if connection != nil, !fallbackActive {
            return true
        }
        let now = Date()
        if now.timeIntervalSince(lastConnectAttempt) < retryInterval {
            return false
        }
        lastConnectAttempt = now

        guard let candidate = HelperConnection(path: socketPath) else {
            markFallback()
            return false
        }
        do {
            let response = try candidate.send(.ping)
            guard response.ok else { throw HelperClientError.invalidResponse }
            connection = candidate
            fallbackActive = false
            sentPowerOn = false
            return true
        } catch {
            candidate.close()
            markFallback()
            return false
        }
    }

    private func handleFailure(_ error: Error) {
        connection?.close()
        connection = nil
        markFallback()
        FileHandle.standardError.write(
            Data("StudioLamp: 実機LEDバックエンドを mock へ切り替え: \(error)\n".utf8)
        )
    }

    private func markFallback() {
        fallbackActive = true
        sentPowerOn = false
        lastConnectAttempt = Date()
    }
}

public enum LEDBackendFactory {
    /// 既定は実機（ヘルパー未接続なら自動で mock にフォールバック）。
    ///
    /// - `STUDIOLAMP_LED_BACKEND=mock` / `readonly` で明示的に差し替えられる。
    /// - `STUDIOLAMP_HELPER_SOCKET` でヘルパーのソケットパスを上書きできる（テスト用）。
    public static func makeDefault() -> LEDBackend {
        switch ProcessInfo.processInfo.environment["STUDIOLAMP_LED_BACKEND"]?.lowercased() {
        case "mock":
            return MockLEDBackend()
        case "readonly":
            return ReadOnlyLEDBackend()
        default:
            return RealLEDBackend()
        }
    }
}
