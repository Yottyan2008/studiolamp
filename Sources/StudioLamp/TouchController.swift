import AppKit
import ApplicationServices
import Combine
import StudioLampCore
import TouchBridgeCore

@MainActor
final class TouchController: ObservableObject {
    static let shared = TouchController()

    @Published private(set) var snapshot = TouchSnapshot()
    @Published private(set) var settings: TouchSettings

    private let engine = TouchEngine()
    private let configStore: ConfigStore
    private var timer: Timer?

    init(configStore: ConfigStore = ConfigStore()) {
        self.configStore = configStore
        self.settings = configStore.config.touch
    }

    deinit {
        timer?.invalidate()
        engine.stop()
    }

    func start() {
        guard settings.enabled else {
            updateSnapshot()
            return
        }
        engine.configure(
            scrollVariant: settings.scrollVariant,
            scrollMomentum: settings.scrollMomentum,
            momentumTau: settings.momentumTau
        )
        engine.start()
        updateSnapshot()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                self?.updateSnapshot()
            }
        }
    }

    func stop() {
        engine.stop()
        timer?.invalidate()
        timer = nil
        updateSnapshot()
    }

    func setEnabled(_ enabled: Bool) {
        configStore.update { $0.touch.enabled = enabled }
        settings = configStore.config.touch
        if enabled { start() } else { stop() }
    }

    func setScrollVariant(_ value: String) {
        configStore.update { $0.touch.scrollVariant = value }
        settings = configStore.config.touch
        if settings.enabled { start() }
    }

    func setScrollMomentum(_ value: Bool) {
        configStore.update { $0.touch.scrollMomentum = value }
        settings = configStore.config.touch
        if settings.enabled { start() }
    }

    func openAccessibilitySettings() {
        let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    func openLog() {
        let url = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Logs/StudioLamp.log")
        NSWorkspace.shared.open(url)
    }

    private func updateSnapshot() {
        let trusted = AXIsProcessTrusted()
        engine.refreshInputMonitoringAccess()
        let inputMonitoringStatus: InputMonitoringStatus
        switch engine.inputMonitoringAccessRawValue {
        case 0: inputMonitoringStatus = .granted
        case 1: inputMonitoringStatus = .denied
        default: inputMonitoringStatus = .notDetermined
        }
        let state: TouchConnectionState
        if inputMonitoringStatus == .denied {
            state = .permissionRequired
        } else if !engine.enabled {
            state = settings.enabled ? .stopped : .stopped
        } else if engine.deviceConnected {
            state = .connected
        } else if engine.openResult != 0 {
            state = .seizeFailed
        } else {
            state = .waitingForDevice
        }
        snapshot = TouchSnapshot(
            state: state,
            enabled: engine.enabled,
            deviceConnected: engine.deviceConnected,
            statusNote: engine.statusNote,
            accessibilityTrusted: trusted,
            inputMonitoringStatus: inputMonitoringStatus
        )
    }
}
