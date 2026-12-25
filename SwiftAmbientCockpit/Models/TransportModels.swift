import Foundation

/// Active OBD2 transport backend selected by the user.
enum ObdTransportKind: String, CaseIterable, Codable, Identifiable {
    case btstack
    case tcp
    case ble

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .btstack: return "BTstack RFCOMM (JB)"
        case .tcp: return "TCP / WiFi Socket"
        case .ble: return "CoreBluetooth BLE"
        }
    }

    var shortBadge: String {
        switch self {
        case .btstack: return "BTSTACK"
        case .tcp: return "TCP"
        case .ble: return "BLE"
        }
    }
}

/// Lifecycle state of the ELM327 engine and underlying link.
enum ObdConnectionState: String {
    case disconnected = "DISCONNECTED"
    case connecting = "CONNECTING"
    case initializingElm = "INIT_ELM"
    case streaming = "STREAMING"
    case ecuSleepStandby = "ECU_SLEEP_STANDBY"
    case reconnecting = "RECONNECTING"
    case error = "ERROR"

    var isHealthyOrWaiting: Bool {
        self == .streaming || self == .ecuSleepStandby || self == .initializingElm
    }
}

/// Read-only diagnostics snapshot for the OBD2 link.
struct ObdDiagnosticsSnapshot: Equatable {
    var transportKind: ObdTransportKind = .btstack
    var state: ObdConnectionState = .disconnected
    var adapterBanner: String = "--"
    var multiPidEnabled: Bool = false
    var interCommandDelayMs: Int = 18
    var pollHz: Double = 0.0
    var lastRttMs: Double = 0.0
    var reconnectCount: Int = 0
    var consecutiveNoData: Int = 0
    var socketRxCloses: Int = 0
    var lastError: String = ""
}
