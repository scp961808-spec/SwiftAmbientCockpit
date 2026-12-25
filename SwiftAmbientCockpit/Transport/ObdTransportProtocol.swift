import Foundation

/// Abstraction implemented by every OBD2 byte-stream backend (BTstack RFCOMM, TCP/WiFi, CoreBluetooth BLE).
protocol ObdTransportProtocol: AnyObject {
    var kind: ObdTransportKind { get }
    var isConnected: Bool { get }
    var onConnected: (() -> Void)? { get set }
    var onDataReceived: ((Data) -> Void)? { get set }
    var onConnectionLost: ((String) -> Void)? { get set }
    var onStatusLog: ((String) -> Void)? { get set }
    func connect()
    func disconnect()
    func send(_ data: Data) -> Bool
}
