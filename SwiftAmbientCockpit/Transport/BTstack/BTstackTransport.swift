import Foundation

/// OBD2 RFCOMM transport backed by the jailbreak BTstack daemon Unix or TCP socket.
final class BTstackTransport: NSObject, ObdTransportProtocol, BTstackBridgeDelegate {
    let kind: ObdTransportKind = .btstack

    var isConnected: Bool {
        bridge.isChannelOpen
    }

    var onConnected: (() -> Void)?
    var onDataReceived: ((Data) -> Void)?
    var onConnectionLost: ((String) -> Void)?
    var onStatusLog: ((String) -> Void)?

    private let bridge = BTstackBridge()
    private let configLock = NSLock()

    private var macAddress: String
    private var rfcommChannel: UInt8
    private var pin: String
    private var useTcpDaemon: Bool
    private var tcpHost: String
    private var tcpPort: UInt16

    init(
        macAddress: String = "AA:BB:CC:11:22:33",
        rfcommChannel: UInt8 = 1,
        pin: String = "1234",
        useTcpDaemon: Bool = false,
        tcpHost: String = "127.0.0.1",
        tcpPort: UInt16 = 13333
    ) {
        self.macAddress = macAddress
        self.rfcommChannel = rfcommChannel
        self.pin = pin
        self.useTcpDaemon = useTcpDaemon
        self.tcpHost = tcpHost
        self.tcpPort = tcpPort
        super.init()
        bridge.delegate = self
    }

    static func isBTstackAvailableOnDevice() -> Bool {
        BTstackBridge.isBTstackInstalled()
    }

    func updateTarget(
        macAddress: String,
        rfcommChannel: UInt8 = 1,
        pin: String = "1234",
        useTcpDaemon: Bool = false,
        tcpHost: String = "127.0.0.1",
        tcpPort: UInt16 = 13333
    ) {
        configLock.lock()
        self.macAddress = macAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rfcommChannel = max(1, rfcommChannel)
        self.pin = pin.isEmpty ? "1234" : pin
        self.useTcpDaemon = useTcpDaemon
        self.tcpHost = tcpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tcpPort = tcpPort > 0 ? tcpPort : UInt16(BTSTACK_DEFAULT_TCP_PORT)
        configLock.unlock()
    }

    func connect() {
        configLock.lock()
        let mac = macAddress
        let channel = rfcommChannel
        let currentPin = pin
        let useTcp = useTcpDaemon
        let host = tcpHost
        let port = tcpPort
        configLock.unlock()

        DiagnosticBlackBox.shared.logEvent(
            category: "BTSTACK",
            level: "I",
            code: "CONNECT_REQ",
            message: "Conectando \(mac) ch=\(channel) tcp=\(useTcp ? "\(host):\(port)" : "unix")"
        )
        bridge.connect(
            toMAC: mac,
            channel: channel,
            pin: currentPin,
            useTcp: useTcp,
            host: host,
            port: port
        )
    }

    func disconnect() {
        DiagnosticBlackBox.shared.logEvent(
            category: "BTSTACK",
            level: "I",
            code: "DISCONNECT_REQ",
            message: "Desconexión solicitada"
        )
        bridge.disconnect()
    }

    func send(_ data: Data) -> Bool {
        bridge.send(data)
    }

    // MARK: - BTstackBridgeDelegate

    func btstackDidOpenChannel(_ rfcommCID: UInt16, mtu: UInt16) {
        let msg = String(format: "Canal RFCOMM activo (CID=0x%04X, MTU=%u)", rfcommCID, mtu)
        DiagnosticBlackBox.shared.logEvent(category: "BTSTACK", level: "I", code: "RFCOMM_OPEN", message: msg)
        onStatusLog?(msg)
        onConnected?()
    }

    func btstackDidReceive(_ data: Data) {
        onDataReceived?(data)
    }

    func btstackDidDisconnect(withReason reason: String) {
        DiagnosticBlackBox.shared.logEvent(category: "BTSTACK", level: "W", code: "RFCOMM_LOST", message: reason)
        onStatusLog?(reason)
        onConnectionLost?(reason)
    }

    func btstackDidLog(_ message: String) {
        DiagnosticBlackBox.shared.logEvent(category: "BTSTACK", level: "I", code: "DAEMON", message: message)
        onStatusLog?(message)
    }
}
