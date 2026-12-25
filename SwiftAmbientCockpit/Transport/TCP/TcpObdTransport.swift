import Foundation
import Network

/// Low-latency TCP/WiFi ELM327 transport built on Network.framework (iOS 15.0+).
final class TcpObdTransport: ObdTransportProtocol {
    let kind: ObdTransportKind = .tcp

    var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connected
    }

    var onConnected: (() -> Void)?
    var onDataReceived: ((Data) -> Void)?
    var onConnectionLost: ((String) -> Void)?
    var onStatusLog: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.swiftambient.obd.tcp", qos: .userInitiated)
    private let stateLock = NSLock()
    private let connectTimeoutSec: TimeInterval = 6.0

    private var host: String
    private var port: UInt16
    private var connection: NWConnection?
    private var connectTimeoutItem: DispatchWorkItem?
    private var connected = false
    private var generation: UInt64 = 0

    init(host: String = "192.168.0.10", port: UInt16 = 35000) {
        self.host = host
        self.port = port
    }

    func updateEndpoint(host: String, port: UInt16) {
        stateLock.lock()
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        stateLock.unlock()
    }

    func connect() {
        let gen = beginNewGeneration()
        stateLock.lock()
        let targetHost = host
        let targetPort = port
        stateLock.unlock()

        queue.async { [weak self] in
            guard let self = self, self.isCurrent(gen) else { return }
            self.teardownConnectionOnQueue()

            guard !targetHost.isEmpty, let nwPort = NWEndpoint.Port(rawValue: targetPort), targetPort > 0 else {
                let msg = "Endpoint TCP inválido: \(targetHost):\(targetPort)"
                self.logAndFail(msg, code: "INVALID_ENDPOINT", generation: gen)
                return
            }

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 5
            tcpOptions.keepaliveInterval = 2
            tcpOptions.keepaliveCount = 3

            let params = NWParameters(tls: nil, tcp: tcpOptions)
            let conn = NWConnection(
                host: NWEndpoint.Host(targetHost),
                port: nwPort,
                using: params
            )
            self.connection = conn

            let msg = "Conectando TCP \(targetHost):\(targetPort)..."
            DiagnosticBlackBox.shared.logEvent(category: "TCP", level: "I", code: "CONNECT_START", message: msg)
            self.onStatusLog?(msg)

            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self = self, self.isCurrent(gen), !self.isConnected else { return }
                self.teardownConnectionOnQueue()
                self.logAndFail(
                    "Timeout conectando TCP \(targetHost):\(targetPort)",
                    code: "CONNECT_TIMEOUT",
                    generation: gen
                )
            }
            self.connectTimeoutItem = timeoutItem
            self.queue.asyncAfter(deadline: .now() + self.connectTimeoutSec, execute: timeoutItem)

            conn.stateUpdateHandler = { [weak self] state in
                guard let self = self, self.isCurrent(gen) else { return }
                self.handleState(state, host: targetHost, port: targetPort, generation: gen)
            }
            conn.start(queue: self.queue)
        }
    }

    func disconnect() {
        _ = beginNewGeneration()
        queue.async { [weak self] in
            self?.teardownConnectionOnQueue()
        }
    }

    func send(_ data: Data) -> Bool {
        guard isConnected else { return false }
        if data.isEmpty { return true }

        var queued = false
        stateLock.lock()
        let activeConn = connection
        stateLock.unlock()

        guard let conn = activeConn else { return false }
        queued = true
        let gen = currentGeneration()

        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self = self, let error = error, self.isCurrent(gen) else { return }
            self.queue.async {
                guard self.isCurrent(gen) else { return }
                self.teardownConnectionOnQueue()
                self.logAndFail(
                    "Error TX TCP: \(error.localizedDescription)",
                    code: "TX_FAIL",
                    generation: gen
                )
            }
        })
        return queued
    }

    // MARK: - Internal

    private func handleState(_ state: NWConnection.State, host: String, port: UInt16, generation gen: UInt64) {
        switch state {
        case .ready:
            connectTimeoutItem?.cancel()
            connectTimeoutItem = nil
            setConnected(true)
            let msg = "TCP conectado a \(host):\(port)"
            DiagnosticBlackBox.shared.logEvent(category: "TCP", level: "I", code: "READY", message: msg)
            onStatusLog?(msg)
            onConnected?()
            receiveNextChunk(generation: gen)

        case .waiting(let error):
            let msg = "TCP esperando red (\(host):\(port)): \(error.localizedDescription)"
            DiagnosticBlackBox.shared.logEvent(category: "TCP", level: "W", code: "WAITING", message: msg)
            onStatusLog?(msg)

        case .failed(let error):
            teardownConnectionOnQueue()
            logAndFail("TCP falló: \(error.localizedDescription)", code: "FAILED", generation: gen)

        case .cancelled:
            setConnected(false)

        case .setup, .preparing:
            break

        @unknown default:
            break
        }
    }

    private func receiveNextChunk(generation gen: UInt64) {
        guard isCurrent(gen), let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] content, _, isComplete, error in
            guard let self = self, self.isCurrent(gen) else { return }

            if let data = content, !data.isEmpty {
                self.onDataReceived?(data)
            }

            if let error = error {
                self.teardownConnectionOnQueue()
                self.logAndFail("TCP RX cerrado: \(error.localizedDescription)", code: "RX_ERROR", generation: gen)
                return
            }

            if isComplete {
                self.teardownConnectionOnQueue()
                self.logAndFail("TCP cerrado por el adaptador (EOF)", code: "RX_EOF", generation: gen)
                return
            }

            self.receiveNextChunk(generation: gen)
        }
    }

    private func teardownConnectionOnQueue() {
        connectTimeoutItem?.cancel()
        connectTimeoutItem = nil
        setConnected(false)

        stateLock.lock()
        let oldConn = connection
        connection = nil
        stateLock.unlock()

        oldConn?.stateUpdateHandler = nil
        oldConn?.cancel()
    }

    private func logAndFail(_ reason: String, code: String, generation gen: UInt64) {
        guard isCurrent(gen) else { return }
        _ = beginNewGeneration()
        DiagnosticBlackBox.shared.logEvent(category: "TCP", level: "W", code: code, message: reason)
        onStatusLog?(reason)
        onConnectionLost?(reason)
    }

    private func setConnected(_ value: Bool) {
        stateLock.lock()
        connected = value
        stateLock.unlock()
    }

    private func beginNewGeneration() -> UInt64 {
        stateLock.lock()
        generation &+= 1
        connected = false
        let gen = generation
        stateLock.unlock()
        return gen
    }

    private func currentGeneration() -> UInt64 {
        stateLock.lock()
        let gen = generation
        stateLock.unlock()
        return gen
    }

    private func isCurrent(_ gen: UInt64) -> Bool {
        stateLock.lock()
        let match = (generation == gen)
        stateLock.unlock()
        return match
    }
}
