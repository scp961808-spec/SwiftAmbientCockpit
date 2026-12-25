import CoreBluetooth
import Foundation

/// CoreBluetooth BLE ELM327 transport supporting FFF0/FFE0/18F0 UART profiles (iOS 15.0+).
final class BleObdTransport: NSObject, ObdTransportProtocol, CBCentralManagerDelegate, CBPeripheralDelegate {
    let kind: ObdTransportKind = .ble

    var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connected
    }

    var onConnected: (() -> Void)?
    var onDataReceived: ((Data) -> Void)?
    var onConnectionLost: ((String) -> Void)?
    var onStatusLog: ((String) -> Void)?

    private struct BleProfile {
        let service: CBUUID
        let notifyChar: CBUUID
        let writeChar: CBUUID
    }

    private static let supportedProfiles: [BleProfile] = [
        BleProfile(service: CBUUID(string: "FFF0"), notifyChar: CBUUID(string: "FFF1"), writeChar: CBUUID(string: "FFF2")),
        BleProfile(service: CBUUID(string: "FFE0"), notifyChar: CBUUID(string: "FFE1"), writeChar: CBUUID(string: "FFE1")),
        BleProfile(service: CBUUID(string: "18F0"), notifyChar: CBUUID(string: "2AF0"), writeChar: CBUUID(string: "2AF1"))
    ]

    private static let serviceUUIDs: [CBUUID] = supportedProfiles.map(\.service)
    private static let knownNameTokens: [String] = [
        "OBD", "ELM", "VEEPEAK", "VGATE", "ICAR", "KONNWEI", "VLINK", "BLE-OBD", "CARISTA"
    ]

    private let queue = DispatchQueue(label: "com.swiftambient.obd.ble", qos: .userInitiated)
    private let stateLock = NSLock()
    private let scanTimeoutSec: TimeInterval = 12.0

    private let targetPeripheralNameHint: String?
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var notifyCharacteristic: CBCharacteristic?
    private var writeCharacteristic: CBCharacteristic?
    private var activeProfile: BleProfile?
    private var scanTimeoutItem: DispatchWorkItem?

    private var wantsConnection = false
    private var connected = false
    private var didEmitConnected = false
    private var generation: UInt64 = 0

    init(targetPeripheralNameHint: String? = nil) {
        let cleaned = targetPeripheralNameHint?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.targetPeripheralNameHint = (cleaned?.isEmpty == false) ? cleaned : nil
        super.init()
    }

    func connect() {
        let gen = beginNewGeneration()
        queue.async { [weak self] in
            guard let self = self, self.isCurrent(gen) else { return }
            self.wantsConnection = true
            self.teardownPeripheralOnQueue()

            if self.central == nil {
                self.central = CBCentralManager(
                    delegate: self,
                    queue: self.queue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false]
                )
                return
            }

            if let manager = self.central {
                self.handleCentralState(manager, generation: gen)
            }
        }
    }

    func disconnect() {
        _ = beginNewGeneration()
        queue.async { [weak self] in
            guard let self = self else { return }
            self.wantsConnection = false
            self.scanTimeoutItem?.cancel()
            self.scanTimeoutItem = nil
            self.central?.stopScan()
            self.teardownPeripheralOnQueue()
        }
    }

    func send(_ data: Data) -> Bool {
        guard isConnected else { return false }
        if data.isEmpty { return true }

        stateLock.lock()
        let activePeripheral = peripheral
        let activeWriteChar = writeCharacteristic
        stateLock.unlock()

        guard let target = activePeripheral, let char = activeWriteChar else {
            return false
        }

        let writeType: CBCharacteristicWriteType = char.properties.contains(.write)
            ? .withResponse
            : .withoutResponse
        let maxLen = max(20, target.maximumWriteValueLength(for: writeType))

        queue.async {
            var offset = 0
            while offset < data.count {
                let end = min(offset + maxLen, data.count)
                let slice = data.subdata(in: offset..<end)
                target.writeValue(slice, for: char, type: writeType)
                offset = end
            }
        }
        return true
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let gen = currentGeneration()
        guard wantsConnection else { return }
        handleCentralState(central, generation: gen)
    }

    private func handleCentralState(_ central: CBCentralManager, generation gen: UInt64) {
        guard isCurrent(gen), wantsConnection else { return }

        switch central.state {
        case .poweredOn:
            startScanning(central, generation: gen)
        case .poweredOff:
            failAndStop("Bluetooth del iPad apagado (BLE OBD)", code: "BT_OFF", generation: gen)
        case .unauthorized:
            failAndStop("Sin permiso de Bluetooth para OBD BLE", code: "BT_UNAUTH", generation: gen)
        case .unsupported:
            failAndStop("Hardware BLE no soportado", code: "BT_UNSUPPORTED", generation: gen)
        case .resetting:
            emitStatus("Bluetooth reiniciándose...")
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func startScanning(_ central: CBCentralManager, generation gen: UInt64) {
        scanTimeoutItem?.cancel()
        emitStatus("Escaneando adaptador OBD2 BLE (FFF0/FFE0/18F0)...")
        DiagnosticBlackBox.shared.logEvent(category: "BLE_OBD", level: "I", code: "SCAN_START", message: "Iniciando scan OBD BLE")

        // Scan without service filter because many ELM327 BLE clones omit UUIDs from advertising packets.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])

        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.isCurrent(gen), self.wantsConnection, self.peripheral == nil else { return }
            self.central?.stopScan()
            self.failAndStop("No se encontró adaptador OBD2 BLE en \(Int(self.scanTimeoutSec))s", code: "SCAN_TIMEOUT", generation: gen)
        }
        scanTimeoutItem = timeout
        queue.asyncAfter(deadline: .now() + scanTimeoutSec, execute: timeout)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let gen = currentGeneration()
        guard wantsConnection, self.peripheral == nil else { return }

        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        let name = (peripheral.name ?? advName).uppercased()

        // Never bind to the ambient LED strip controller.
        if name.contains("LEDBLE") || name.contains("BLEDOM") {
            return
        }

        let advServices = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let matchesService = advServices.contains { Self.serviceUUIDs.contains($0) }
        let matchesHint: Bool
        if let hint = targetPeripheralNameHint {
            matchesHint = name.contains(hint.uppercased())
        } else {
            matchesHint = Self.knownNameTokens.contains { name.contains($0) }
        }

        guard matchesHint || (targetPeripheralNameHint == nil && matchesService) else { return }

        scanTimeoutItem?.cancel()
        scanTimeoutItem = nil
        central.stopScan()

        stateLock.lock()
        self.peripheral = peripheral
        stateLock.unlock()

        peripheral.delegate = self
        let display = peripheral.name ?? (advName.isEmpty ? peripheral.identifier.uuidString : advName)
        emitStatus("Conectando a BLE OBD '\(display)' (RSSI \(RSSI))...")
        DiagnosticBlackBox.shared.logEvent(category: "BLE_OBD", level: "I", code: "FOUND", message: "Encontrado \(display)")
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral == self.peripheral else { return }
        didEmitConnected = false
        emitStatus("Descubriendo servicios GATT OBD2...")
        peripheral.discoverServices(Self.serviceUUIDs)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let gen = currentGeneration()
        guard peripheral == self.peripheral else { return }
        let detail = error?.localizedDescription ?? "error desconocido"
        teardownPeripheralOnQueue()
        failAndStop("Fallo conectando OBD BLE: \(detail)", code: "CONNECT_FAIL", generation: gen)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let gen = currentGeneration()
        guard peripheral == self.peripheral else { return }
        let detail = error?.localizedDescription ?? "desconexión remota"
        teardownPeripheralOnQueue()
        if wantsConnection {
            failAndStop("OBD BLE desconectado: \(detail)", code: "DISCONNECTED", generation: gen)
        }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let gen = currentGeneration()
        guard peripheral == self.peripheral else { return }
        if let error = error {
            teardownPeripheralOnQueue()
            failAndStop("Error servicios GATT: \(error.localizedDescription)", code: "SVC_ERR", generation: gen)
            return
        }

        let services = peripheral.services ?? []
        for profile in Self.supportedProfiles {
            if let svc = services.first(where: { $0.uuid == profile.service }) {
                activeProfile = profile
                peripheral.discoverCharacteristics(nil, for: svc)
                return
            }
        }

        teardownPeripheralOnQueue()
        failAndStop("El periférico BLE no expone FFF0, FFE0 ni 18F0", code: "NO_PROFILE", generation: gen)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let gen = currentGeneration()
        guard peripheral == self.peripheral else { return }
        if let error = error {
            teardownPeripheralOnQueue()
            failAndStop("Error características GATT: \(error.localizedDescription)", code: "CHAR_ERR", generation: gen)
            return
        }

        let chars = service.characteristics ?? []
        let profile = activeProfile

        let chosenNotify = chars.first(where: { $0.uuid == profile?.notifyChar && ($0.properties.contains(.notify) || $0.properties.contains(.indicate)) })
            ?? chars.first(where: { $0.properties.contains(.notify) || $0.properties.contains(.indicate) })
        let chosenWrite = chars.first(where: { $0.uuid == profile?.writeChar && ($0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse)) })
            ?? chars.first(where: { $0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse) })

        guard let notifyChar = chosenNotify, let writeChar = chosenWrite else {
            teardownPeripheralOnQueue()
            failAndStop("Faltan características TX/RX en servicio \(service.uuid.uuidString)", code: "MISSING_CHARS", generation: gen)
            return
        }

        stateLock.lock()
        notifyCharacteristic = notifyChar
        writeCharacteristic = writeChar
        stateLock.unlock()

        peripheral.setNotifyValue(true, for: notifyChar)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let gen = currentGeneration()
        guard peripheral == self.peripheral, characteristic == notifyCharacteristic else { return }
        if let error = error {
            teardownPeripheralOnQueue()
            failAndStop("No se pudo activar notify BLE: \(error.localizedDescription)", code: "NOTIFY_ERR", generation: gen)
            return
        }
        guard characteristic.isNotifying, writeCharacteristic != nil, !didEmitConnected else { return }
        didEmitConnected = true
        setConnected(true)
        let msg = "OBD BLE listo (\(activeProfile?.service.uuidString ?? "GATT"))"
        DiagnosticBlackBox.shared.logEvent(category: "BLE_OBD", level: "I", code: "READY", message: msg)
        onStatusLog?(msg)
        onConnected?()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        onDataReceived?(data)
    }

    // MARK: - Helpers

    private func emitStatus(_ message: String) {
        onStatusLog?(message)
    }

    private func failAndStop(_ reason: String, code: String, generation gen: UInt64) {
        guard isCurrent(gen) else { return }
        wantsConnection = false
        _ = beginNewGeneration()
        DiagnosticBlackBox.shared.logEvent(category: "BLE_OBD", level: "W", code: code, message: reason)
        onStatusLog?(reason)
        onConnectionLost?(reason)
    }

    private func teardownPeripheralOnQueue() {
        scanTimeoutItem?.cancel()
        scanTimeoutItem = nil
        setConnected(false)
        didEmitConnected = false

        stateLock.lock()
        let oldPeripheral = peripheral
        peripheral = nil
        notifyCharacteristic = nil
        writeCharacteristic = nil
        activeProfile = nil
        stateLock.unlock()

        if let p = oldPeripheral {
            p.delegate = nil
            central?.cancelPeripheralConnection(p)
        }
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
