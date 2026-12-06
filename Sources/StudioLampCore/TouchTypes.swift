import Foundation

public enum TouchConnectionState: String, Codable, Equatable {
    case stopped
    case waitingForDisplay
    case waitingForDevice
    case connected
    case seizeFailed
    case permissionRequired
    case error
}

public enum InputMonitoringStatus: String, Codable, Equatable {
    case granted
    case denied
    case notDetermined
}

public struct TouchSnapshot: Equatable {
    public var state: TouchConnectionState
    public var enabled: Bool
    public var deviceConnected: Bool
    public var statusNote: String
    public var accessibilityTrusted: Bool
    public var inputMonitoringStatus: InputMonitoringStatus

    public init(state: TouchConnectionState = .stopped,
                enabled: Bool = false,
                deviceConnected: Bool = false,
                statusNote: String = "未起動",
                accessibilityTrusted: Bool = false,
                inputMonitoringStatus: InputMonitoringStatus = .notDetermined) {
        self.state = state
        self.enabled = enabled
        self.deviceConnected = deviceConnected
        self.statusNote = statusNote
        self.accessibilityTrusted = accessibilityTrusted
        self.inputMonitoringStatus = inputMonitoringStatus
    }
}

