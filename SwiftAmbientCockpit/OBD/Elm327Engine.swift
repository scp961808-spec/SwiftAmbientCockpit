import Foundation

/// Serialized ELM327 v1.5 telemetry engine built from real 2020 Suzuki Swift K10C +
/// Aisin TA6 (TF-73SC) wire logs.
///
/// Key guarantees:
/// - `multiPidEnabled = false` by default (avoids garbled clone ISO-TP on `010C0B0D11`).
/// - Strict `>` prompt flow control with serialized TX/RX (`DispatchSemaphore`).
/// - Mandatory post-prompt anti-saturation delay (`interCommandDelayMs`, default `18 ms`,
///   clamped `15...50 ms`) AFTER receiving `>` before the next TX.
/// - Fast loop polls `010C1` (RPM), `010B` (MAP -> Boost), `010D` (VSS) individually;
///   calibrates `0133` (BARO) on init so Turbo Boost is never frozen.
/// - Enters `.ecuSleepStandby` cleanly after 5 consecutive `NO DATA` on fast PIDs when
///   `ATRV > 11.8 V`, keeping the socket open and polling `0100` + `ATRV` every 2.0 s.
/// - Fast reconnect `< 2 s` (`0.7s -> 1.2s -> 1.8s`) on connection loss or failed `ATRV`.
final class Elm327Engine {
    static let defaultInterCommandDelayMs: Int = 18
    static let minInterCommandDelayMs: Int = 15
    static let maxInterCommandDelayMs: Int = 50
    static let sleepNoDataThreshold: Int = 5
    static let sleepMinBatteryVolts: Double = 11.8
    static let standbyPollIntervalSec: TimeInterval = 2.0
    static let secondaryIntervalSec: TimeInterval = 0.400
    static let reconnectBackoffsSec: [TimeInterval] = [0.7, 1.2, 1.8]

    private let stateLock = NSLock()
    private let rxLock = NSLock()
    private let workerQueue = DispatchQueue(label: "com.swiftambient.elm327.worker", qos: .userInitiated)
    private let callbackQueue = DispatchQueue(label: "com.swiftambient.elm327.callbacks", qos: .userInteractive)

    private var transport: ObdTransportProtocol
    private let autoReconnect: Bool
    private let gearEstimator = Ta6GearEstimator()

    private var _multiPidEnabled: Bool
    private var _interCommandDelayMs: Int
    private var snapshot = TelemetrySnapshot()
    private var diagnostics = ObdDiagnosticsSnapshot()

    // Lifecycle & concurrency control (guarded by stateLock)
    private var desiredRunning: Bool = false
    private var workerActive: Bool = false
    private var pausedForDemo: Bool = false
    private var sessionToken: UInt64 = 0
    private var pendingScanCompletion: ((TcmScanReport) -> Void)?
    private var scanInProgress: Bool = false

    // Transport signaling
    private let wakeSemaphore = DispatchSemaphore(value: 0)
    private var connectSemaphore: DispatchSemaphore?
    private var rxBuffer = Data()
    private var rxSawPrompt: Bool = false
    private var activeWaitSemaphore: DispatchSemaphore?
    private var linkLostDuringWait: Bool = false
    private var lastPromptUptime: TimeInterval = 0.0

    // Polling statistics (accessed on workerQueue)
    private var pollTimestamps: [TimeInterval] = []
    private var fuelRailNoDataCount: Int = 0
    private var fuelRailSkipped: Bool = false
    private var secondaryIndex: Int = 0
    private var lastSecondaryUptime: TimeInterval = 0.0
    private var consecutiveTimeoutsNoPrompt: Int = 0

    var multiPidEnabled: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _multiPidEnabled
        }
        set {
            stateLock.lock()
            _multiPidEnabled = newValue
            diagnostics.multiPidEnabled = newValue
            let diagCopy = diagnostics
            stateLock.unlock()
            DiagnosticBlackBox.shared.logEvent(
                category: "OBD",
                level: "I",
                code: "MULTIPID_CFG",
                message: "multiPidEnabled=\(newValue)"
            )
            emitDiagnostics(diagCopy)
        }
    }

    var interCommandDelayMs: Int {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _interCommandDelayMs
        }
        set {
            let clamped = Self.clampDelayMs(newValue)
            stateLock.lock()
            _interCommandDelayMs = clamped
            diagnostics.interCommandDelayMs = clamped
            let diagCopy = diagnostics
            stateLock.unlock()
            emitDiagnostics(diagCopy)
        }
    }

    var onTelemetryUpdated: ((TelemetrySnapshot) -> Void)?
    var onDiagnosticsUpdated: ((ObdDiagnosticsSnapshot) -> Void)?
    var onStateChanged: ((ObdConnectionState) -> Void)?

    init(
        transport: ObdTransportProtocol,
        multiPidEnabled: Bool = false,
        interCommandDelayMs: Int = 18,
        autoReconnect: Bool = true
    ) {
        let clampedDelay = Self.clampDelayMs(interCommandDelayMs)
        self.transport = transport
        self._multiPidEnabled = multiPidEnabled
        self._interCommandDelayMs = clampedDelay
        self.autoReconnect = autoReconnect
        self.diagnostics.transportKind = transport.kind
        self.diagnostics.multiPidEnabled = multiPidEnabled
        self.diagnostics.interCommandDelayMs = clampedDelay
    }

    deinit {
        stopInternal(notifyCallbacks: false)
    }

    func start() {
        stateLock.lock()
        if desiredRunning && workerActive {
            stateLock.unlock()
            wakeSemaphore.signal()
            return
        }
        desiredRunning = true
        sessionToken &+= 1
        let myToken = sessionToken
        let activeTransport = transport
        let shouldLaunch = !workerActive
        if shouldLaunch {
            workerActive = true
        }
        stateLock.unlock()

        attachCallbacks(to: activeTransport, token: myToken)
        DiagnosticBlackBox.shared.logEvent(
            category: "OBD",
            level: "I",
            code: "ENGINE_START",
            message: "Elm327Engine iniciado (\(activeTransport.kind.rawValue), delay=\(interCommandDelayMs)ms, multiPid=\(multiPidEnabled))"
        )

        if shouldLaunch {
            workerQueue.async { [weak self] in
                self?.runWorkerLoop(token: myToken)
            }
        } else {
            wakeSemaphore.signal()
        }
    }

    func stop() {
        stopInternal(notifyCallbacks: true)
    }

    private func stopInternal(notifyCallbacks: Bool) {
        stateLock.lock()
        let wasRunning = desiredRunning
        desiredRunning = false
        sessionToken &+= 1
        let activeTransport = transport
        let pendingScan = pendingScanCompletion
        pendingScanCompletion = nil
        diagnostics.pollHz = 0.0
        stateLock.unlock()

        detachCallbacks(from: activeTransport)
        unblockWaitersForAbort()
        wakeSemaphore.signal()
        activeTransport.disconnect()

        if let pendingScan = pendingScan {
            let emptyReport = TcmScanReport(
                timestamp: Date(),
                entries: [],
                positiveResponses: [],
                reportFileURL: nil,
                summaryText: "TCM 7E1: escaneo cancelado (motor detenido)"
            )
            DispatchQueue.main.async {
                pendingScan(emptyReport)
            }
        }

        if notifyCallbacks {
            transitionState(.disconnected)
        } else {
            stateLock.lock()
            diagnostics.state = .disconnected
            stateLock.unlock()
        }
        if wasRunning {
            DiagnosticBlackBox.shared.logEvent(
                category: "OBD",
                level: "I",
                code: "ENGINE_STOP",
                message: "Elm327Engine detenido"
            )
        }
    }

    func switchTransport(_ newTransport: ObdTransportProtocol) {
        stateLock.lock()
        let oldTransport = transport
        let shouldRestart = desiredRunning
        transport = newTransport
        sessionToken &+= 1
        let newToken = sessionToken
        diagnostics.transportKind = newTransport.kind
        diagnostics.adapterBanner = "--"
        diagnostics.pollHz = 0.0
        diagnostics.lastRttMs = 0.0
        diagnostics.consecutiveNoData = 0
        diagnostics.lastError = ""
        let diagCopy = diagnostics
        stateLock.unlock()

        detachCallbacks(from: oldTransport)
        unblockWaitersForAbort()
        wakeSemaphore.signal()
        oldTransport.disconnect()

        DiagnosticBlackBox.shared.logEvent(
            category: "OBD",
            level: "I",
            code: "TRANSPORT_SWITCH",
            message: "Cambio de transporte: \(oldTransport.kind.rawValue) -> \(newTransport.kind.rawValue)"
        )
        emitDiagnostics(diagCopy)

        if shouldRestart {
            attachCallbacks(to: newTransport, token: newToken)
            stateLock.lock()
            let needWorker = !workerActive
            if needWorker {
                workerActive = true
            }
            stateLock.unlock()
            if needWorker {
                workerQueue.async { [weak self] in
                    self?.runWorkerLoop(token: newToken)
                }
            } else {
                wakeSemaphore.signal()
            }
        }
    }

    /// Synchronously purges dynamic telemetry and gear debounce history before returning to
    /// a real ELM327 session so Demo values (`D1`, `atfTempC = 42.3 °C`, boost) never linger.
    func prepareForRealSessionPurge() {
        stateLock.lock()
        snapshot.purgeForRealSession()
        gearEstimator.reset()
        let cleanCopy = snapshot
        stateLock.unlock()

        DiagnosticBlackBox.shared.logEvent(
            category: "OBD",
            level: "I",
            code: "REAL_SESSION_PURGE",
            message: "Telemetría purgada antes de sesión real (atf=nil, boost=nil, gear=--)"
        )
        onTelemetryUpdated?(cleanCopy)
    }

    func setPausedForDemo(_ paused: Bool) {
        stateLock.lock()
        let changed = (pausedForDemo != paused)
        pausedForDemo = paused
        if paused {
            diagnostics.pollHz = 0.0
        }
        let diagCopy = diagnostics
        stateLock.unlock()

        if changed {
            DiagnosticBlackBox.shared.logEvent(
                category: "OBD",
                level: "I",
                code: paused ? "PAUSE_FOR_DEMO" : "RESUME_FROM_DEMO",
                message: paused ? "Polling pausado por modo Demo" : "Polling reanudado desde modo Demo"
            )
            emitDiagnostics(diagCopy)
            wakeSemaphore.signal()
        }
    }

    /// Schedules a strictly read-only `7E1` TCM sweep, pausing normal polling safely
    /// until the scanner finishes and restores `ATSH 7DF`, `ATCRA`, `ATH0`.
    func runSafeTcm7E1Scan(completion: @escaping (TcmScanReport) -> Void) {
        stateLock.lock()
        let running = desiredRunning
        let activeTransport = transport
        if !running && !activeTransport.isConnected {
            stateLock.unlock()
            let report = TcmScanReport(
                timestamp: Date(),
                entries: [],
                positiveResponses: [],
                reportFileURL: nil,
                summaryText: "TCM 7E1: sin conexión OBD activa"
            )
            DispatchQueue.main.async {
                completion(report)
            }
            return
        }
        if pendingScanCompletion != nil || scanInProgress {
            stateLock.unlock()
            let report = TcmScanReport(
                timestamp: Date(),
                entries: [],
                positiveResponses: [],
                reportFileURL: nil,
                summaryText: "TCM 7E1: escaneo ya en progreso"
            )
            DispatchQueue.main.async {
                completion(report)
            }
            return
        }
        pendingScanCompletion = completion
        stateLock.unlock()

        wakeSemaphore.signal()
    }

    func diagnosticsSnapshot() -> ObdDiagnosticsSnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return diagnostics
    }

    func currentTelemetrySnapshot() -> TelemetrySnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return snapshot
    }

    // MARK: - Transport Wiring

    private func attachCallbacks(to target: ObdTransportProtocol, token: UInt64) {
        target.onConnected = { [weak self] in
            self?.handleConnected(token: token)
        }
        target.onDataReceived = { [weak self] data in
            self?.handleDataReceived(data, token: token)
        }
        target.onConnectionLost = { [weak self] reason in
            self?.handleConnectionLost(reason: reason, token: token)
        }
        target.onStatusLog = { message in
            DiagnosticBlackBox.shared.logEvent(
                category: "LINK",
                level: "D",
                code: "TRANSPORT_LOG",
                message: message
            )
        }
    }

    private func detachCallbacks(from target: ObdTransportProtocol) {
        target.onConnected = nil
        target.onDataReceived = nil
        target.onConnectionLost = nil
        target.onStatusLog = nil
    }

    private func handleConnected(token: UInt64) {
        guard isCurrentToken(token) else { return }
        rxLock.lock()
        let sem = connectSemaphore
        connectSemaphore = nil
        linkLostDuringWait = false
        rxLock.unlock()
        sem?.signal()
        wakeSemaphore.signal()
    }

    private func handleDataReceived(_ data: Data, token: UInt64) {
        guard !data.isEmpty, isCurrentToken(token) else { return }
        rxLock.lock()
        guard let sem = activeWaitSemaphore else {
            rxLock.unlock()
            return
        }
        rxBuffer.append(data)
        let sawPrompt = data.contains(0x3E) // '>'
        if sawPrompt {
            rxSawPrompt = true
        }
        rxLock.unlock()
        if sawPrompt {
            sem.signal()
        }
    }

    private func handleConnectionLost(reason: String, token: UInt64) {
        guard isCurrentToken(token) else { return }
        stateLock.lock()
        diagnostics.socketRxCloses += 1
        diagnostics.lastError = reason
        diagnostics.pollHz = 0.0
        let diagCopy = diagnostics
        stateLock.unlock()

        DiagnosticBlackBox.shared.logEvent(
            category: "LINK",
            level: "W",
            code: "CONN_LOST",
            message: reason
        )
        emitDiagnostics(diagCopy)

        rxLock.lock()
        linkLostDuringWait = true
        let activeSem = activeWaitSemaphore
        let connSem = connectSemaphore
        connectSemaphore = nil
        rxLock.unlock()

        activeSem?.signal()
        connSem?.signal()
        wakeSemaphore.signal()
    }

    private func unblockWaitersForAbort() {
        rxLock.lock()
        linkLostDuringWait = true
        let activeSem = activeWaitSemaphore
        let connSem = connectSemaphore
        activeWaitSemaphore = nil
        connectSemaphore = nil
        rxBuffer.removeAll(keepingCapacity: false)
        rxSawPrompt = false
        rxLock.unlock()

        activeSem?.signal()
        connSem?.signal()
    }

    private func isCurrentToken(_ token: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sessionToken == token
    }

    private func shouldKeepWorking(token: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return desiredRunning && sessionToken == token
    }

    private func activeSessionTransport() -> ObdTransportProtocol {
        stateLock.lock()
        defer { stateLock.unlock() }
        return transport
    }

    // MARK: - Worker Loop

    private func runWorkerLoop(token initialToken: UInt64) {
        var currentToken = initialToken
        var reconnectAttempt = 0
        var isFirstConnect = true

        defer {
            stateLock.lock()
            workerActive = false
            stateLock.unlock()
        }

        while true {
            stateLock.lock()
            guard desiredRunning else {
                stateLock.unlock()
                return
            }
            if sessionToken != currentToken {
                currentToken = sessionToken
                reconnectAttempt = 0
                isFirstConnect = true
            }
            let isPaused = pausedForDemo
            let hasPendingScan = (pendingScanCompletion != nil)
            let activeTransport = transport
            stateLock.unlock()

            if isPaused && !hasPendingScan {
                waitWake(timeoutSec: 0.25)
                continue
            }

            if hasPendingScan && activeTransport.isConnected {
                executePendingTcmScanIfNeeded(transport: activeTransport, token: currentToken)
                continue
            }

            // Connect / Fast Reconnect (< 2 s backoff: 0.7s -> 1.2s -> 1.8s).
            if !activeTransport.isConnected {
                if !isFirstConnect {
                    if !autoReconnect {
                        transitionState(.error, lastError: "Enlace OBD perdido")
                        return
                    }
                    let delay = Self.reconnectBackoffsSec[min(reconnectAttempt, Self.reconnectBackoffsSec.count - 1)]
                    reconnectAttempt += 1

                    stateLock.lock()
                    diagnostics.reconnectCount += 1
                    diagnostics.pollHz = 0.0
                    let diagCopy = diagnostics
                    stateLock.unlock()

                    transitionState(.reconnecting)
                    emitDiagnostics(diagCopy)
                    DiagnosticBlackBox.shared.logEvent(
                        category: "LINK",
                        level: "I",
                        code: "FAST_RECONNECT",
                        message: String(format: "Reconectando en %.1fs (intento #%d)", delay, diagCopy.reconnectCount)
                    )
                    waitWake(timeoutSec: delay)
                    if !shouldKeepWorking(token: currentToken) { continue }
                } else {
                    transitionState(.connecting)
                }

                isFirstConnect = false
                let connected = connectAndWait(transport: activeTransport, token: currentToken, timeoutSec: 4.0)
                if !connected {
                    stateLock.lock()
                    diagnostics.lastError = "Timeout conectando \(activeTransport.kind.rawValue)"
                    let diagCopy = diagnostics
                    stateLock.unlock()
                    emitDiagnostics(diagCopy)
                    activeTransport.disconnect()
                    continue
                }
            }

            // Initialize ELM327 v1.5 sequence + ATRV + 0133 BARO.
            guard performElmInit(transport: activeTransport, token: currentToken) else {
                activeTransport.disconnect()
                isFirstConnect = false
                continue
            }

            // Stable session achieved: reset backoff and begin fast polling.
            reconnectAttempt = 0
            pollTimestamps.removeAll(keepingCapacity: true)
            fuelRailNoDataCount = 0
            fuelRailSkipped = false
            secondaryIndex = 0
            lastSecondaryUptime = 0.0
            consecutiveTimeoutsNoPrompt = 0
            setConsecutiveNoData(0)

            runConnectedPollingLoop(transport: activeTransport, token: currentToken)
        }
    }

    private func connectAndWait(transport: ObdTransportProtocol, token: UInt64, timeoutSec: TimeInterval) -> Bool {
        rxLock.lock()
        let sem = DispatchSemaphore(value: 0)
        connectSemaphore = sem
        linkLostDuringWait = false
        rxLock.unlock()

        transport.connect()
        if transport.isConnected {
            rxLock.lock()
            connectSemaphore = nil
            rxLock.unlock()
            return true
        }

        _ = sem.wait(timeout: .now() + timeoutSec)

        rxLock.lock()
        connectSemaphore = nil
        let lost = linkLostDuringWait
        rxLock.unlock()

        return shouldKeepWorking(token: token) && transport.isConnected && !lost
    }

    private func performElmInit(transport: ObdTransportProtocol, token: UInt64) -> Bool {
        transitionState(.initializingElm)
        DiagnosticBlackBox.shared.logEvent(
            category: "OBD",
            level: "I",
            code: "ELM_INIT_START",
            message: "Secuencia init ELM327 v1.5 (ATZ..ATCAF1, ATRV, 0133)"
        )

        var consecutiveEmptyTimeouts = 0

        for cmd in K10cPidCatalog.initAtCommands {
            if !shouldKeepWorking(token: token) || !transport.isConnected {
                return false
            }
            let timeout: TimeInterval = (cmd == "ATZ") ? 2.5 : 0.85
            let result = sendCommandSync(cmd, on: transport, token: token, timeoutSec: timeout, isAtCommand: true)

            if result.linkFailed {
                return false
            }
            if !result.gotPrompt && result.raw.isEmpty {
                consecutiveEmptyTimeouts += 1
                if consecutiveEmptyTimeouts >= 3 {
                    setLastError("Sin respuesta prompt '>' durante init")
                    return false
                }
            } else {
                consecutiveEmptyTimeouts = 0
            }

            if cmd == "ATZ" {
                let banner = extractAdapterBanner(from: result.raw)
                if !banner.isEmpty {
                    stateLock.lock()
                    diagnostics.adapterBanner = banner
                    let diagCopy = diagnostics
                    stateLock.unlock()
                    emitDiagnostics(diagCopy)
                } else if result.raw.isEmpty {
                    setLastError("ATZ sin respuesta")
                    return false
                }
            }
        }

        // Read live battery voltage via ATRV; invalid/failed ATRV triggers fast reconnect.
        let atrvResult = sendCommandSync("ATRV", on: transport, token: token, timeoutSec: 0.9, isAtCommand: true)
        if atrvResult.linkFailed {
            return false
        }
        guard let atrvVolts = K10cPidCatalog.parseAtrv(atrvResult.raw) else {
            setLastError("ATRV falló: '\(compactLog(atrvResult.raw))'")
            DiagnosticBlackBox.shared.logEvent(
                category: "OBD",
                level: "W",
                code: "ATRV_FAIL",
                message: "ATRV inválido durante init (\(compactLog(atrvResult.raw))); reconectando"
            )
            return false
        }

        stateLock.lock()
        snapshot.atrvBatteryV = atrvVolts
        snapshot.isDemoMode = false
        let battSnap = snapshot
        stateLock.unlock()
        emitTelemetry(battSnap)

        // Read barometric pressure (PID 0133) on init for altitude-compensated Turbo Boost.
        let baroResult = sendCommandSync("0133", on: transport, token: token, timeoutSec: 2.0, isAtCommand: false)
        if !baroResult.linkFailed {
            stateLock.lock()
            let calibrated = K10cPidCatalog.applySinglePid(command: "0133", raw: baroResult.raw, into: &snapshot)
            let baroVal = snapshot.baroKpa
            let baroSnap = snapshot
            stateLock.unlock()
            if calibrated {
                DiagnosticBlackBox.shared.logEvent(
                    category: "OBD",
                    level: "I",
                    code: "BARO_CAL",
                    message: String(format: "BARO calibrado (0133): %.1f kPa", baroVal)
                )
                emitTelemetry(baroSnap)
            } else {
                DiagnosticBlackBox.shared.logEvent(
                    category: "OBD",
                    level: "W",
                    code: "BARO_FALLBACK",
                    message: String(format: "0133 sin datos; usando %.1f kPa base", baroVal)
                )
            }
        }

        return shouldKeepWorking(token: token) && transport.isConnected
    }

    private func runConnectedPollingLoop(transport: ObdTransportProtocol, token: UInt64) {
        transitionState(.streaming)
        var consecutiveNoData = 0

        while shouldKeepWorking(token: token) && transport.isConnected {
            // Check for requested safe TCM 7E1 scan or Demo pause between frames.
            if executePendingTcmScanIfNeeded(transport: transport, token: token) {
                consecutiveNoData = 0
                setConsecutiveNoData(0)
                continue
            }

            if isPausedForDemo() {
                waitWake(timeoutSec: 0.2)
                continue
            }

            // Fast loop: individual PIDs by default so Turbo Boost / RPM never freeze.
            let useMultiPid = multiPidEnabled
            var cycleLinkFailed = false

            if useMultiPid {
                let outcome = pollMultiPidFrame(transport: transport, token: token)
                if outcome == .linkFailed { return }
                if outcome == .noData {
                    consecutiveNoData += 1
                    setConsecutiveNoData(consecutiveNoData)
                } else if outcome == .ok {
                    consecutiveNoData = 0
                    setConsecutiveNoData(0)
                }
            } else {
                for pid in K10cPidCatalog.fastLoopPids {
                    if !shouldKeepWorking(token: token) || !transport.isConnected { return }
                    if isPausedForDemo() { break }
                    if hasPendingScan() { break }

                    let outcome = pollFastPid(pid, transport: transport, token: token)
                    switch outcome {
                    case .ok:
                        consecutiveNoData = 0
                        setConsecutiveNoData(0)
                    case .noData:
                        consecutiveNoData += 1
                        setConsecutiveNoData(consecutiveNoData)
                    case .linkFailed:
                        cycleLinkFailed = true
                    case .ignoredError:
                        break
                    }

                    if cycleLinkFailed || consecutiveNoData >= Self.sleepNoDataThreshold {
                        break
                    }
                }
            }

            if cycleLinkFailed { return }

            // Check ECU_SLEEP_STANDBY trigger: 5 consecutive NO DATA on fast PIDs + ATRV > 11.8 V.
            if consecutiveNoData >= Self.sleepNoDataThreshold {
                let standbyOutcome = handleNoDataThreshold(transport: transport, token: token)
                switch standbyOutcome {
                case .wokeOrContinue:
                    consecutiveNoData = 0
                    setConsecutiveNoData(0)
                    transitionState(.streaming)
                    continue
                case .reconnectRequired:
                    transport.disconnect()
                    return
                }
            }

            // Interleave 1 secondary PID per ~400 ms (never blocks fast loop cadence).
            let now = ProcessInfo.processInfo.systemUptime
            if !isPausedForDemo(), !hasPendingScan(), (now - lastSecondaryUptime) >= Self.secondaryIntervalSec {
                lastSecondaryUptime = now
                pollNextSecondaryPid(
                    transport: transport,
                    token: token,
                    allowFuelRailAutoSkip: (consecutiveNoData == 0)
                )
            }
        }
    }

    private enum FastPollOutcome {
        case ok
        case noData
        case ignoredError
        case linkFailed
    }

    private func pollFastPid(_ command: String, transport: ObdTransportProtocol, token: UInt64) -> FastPollOutcome {
        let result = sendCommandSync(command, on: transport, token: token, timeoutSec: 0.70, isAtCommand: false)
        if result.linkFailed {
            return .linkFailed
        }
        if !result.gotPrompt && result.raw.isEmpty {
            consecutiveTimeoutsNoPrompt += 1
            if consecutiveTimeoutsNoPrompt >= 3 {
                setLastError("3 timeouts consecutivos sin prompt '>'")
                return .linkFailed
            }
            return .ignoredError
        }
        consecutiveTimeoutsNoPrompt = 0

        let kind = K10cPidCatalog.classifyResponse(result.raw, echoedCommand: command)
        switch kind {
        case .data:
            var snapToEmit: TelemetrySnapshot? = nil
            stateLock.lock()
            let applied = K10cPidCatalog.applySinglePid(command: command, raw: result.raw, into: &snapshot)
            if applied {
                snapshot.isDemoMode = false
                if let rpm = snapshot.rpm, let vss = snapshot.speedKmh {
                    snapshot.gearDisplay = gearEstimator.update(
                        rpm: rpm,
                        vssKmh: vss,
                        isSportMode: snapshot.isSportMode
                    )
                }
                snapToEmit = snapshot
            }
            stateLock.unlock()

            if let snap = snapToEmit {
                recordPollSample()
                emitTelemetry(snap)
                return .ok
            }
            return .ignoredError

        case .noData, .unableToConnect:
            return .noData

        case .busy:
            Thread.sleep(forTimeInterval: 0.04)
            return .ignoredError

        case .error:
            return .ignoredError
        }
    }

    private func pollMultiPidFrame(transport: ObdTransportProtocol, token: UInt64) -> FastPollOutcome {
        let cmd = "010C0B0D"
        let result = sendCommandSync(cmd, on: transport, token: token, timeoutSec: 0.85, isAtCommand: false)
        if result.linkFailed { return .linkFailed }
        if !result.gotPrompt && result.raw.isEmpty {
            consecutiveTimeoutsNoPrompt += 1
            return consecutiveTimeoutsNoPrompt >= 3 ? .linkFailed : .ignoredError
        }
        consecutiveTimeoutsNoPrompt = 0

        switch K10cPidCatalog.classifyResponse(result.raw, echoedCommand: cmd) {
        case .data(let hex):
            let bytes = K10cPidCatalog.parseBytes(fromHex: hex)
            guard bytes.count >= 8,
                  bytes[0] == 0x41,
                  bytes[1] == 0x0C,
                  bytes[4] == 0x0B,
                  bytes[6] == 0x0D,
                  let rpm = K10cPidCatalog.decodeRpm(a: bytes[2], b: bytes[3]),
                  let mapKpa = K10cPidCatalog.decodeMapKpa(a: bytes[5]),
                  let vss = K10cPidCatalog.decodeVssKmh(a: bytes[7]) else {
                DiagnosticBlackBox.shared.logEvent(
                    category: "OBD",
                    level: "W",
                    code: "MULTIPID_GARBLED",
                    message: "Respuesta multi-PID inválida: \(hex)"
                )
                return .ignoredError
            }
            stateLock.lock()
            snapshot.rpm = rpm
            snapshot.updateMap(mapKpa)
            snapshot.speedKmh = vss
            snapshot.isDemoMode = false
            snapshot.lastUpdateUptime = ProcessInfo.processInfo.systemUptime
            snapshot.gearDisplay = gearEstimator.update(
                rpm: rpm,
                vssKmh: vss,
                isSportMode: snapshot.isSportMode
            )
            let snapCopy = snapshot
            stateLock.unlock()

            recordPollSample()
            emitTelemetry(snapCopy)
            return .ok

        case .noData, .unableToConnect:
            return .noData

        case .busy, .error:
            return .ignoredError
        }
    }

    private func pollNextSecondaryPid(
        transport: ObdTransportProtocol,
        token: UInt64,
        allowFuelRailAutoSkip: Bool
    ) {
        let list = K10cPidCatalog.secondaryPids
        guard !list.isEmpty else { return }

        var attempts = 0
        var chosen: String? = nil
        while attempts < list.count {
            let candidate = list[secondaryIndex % list.count]
            secondaryIndex = (secondaryIndex + 1) % list.count
            attempts += 1
            if candidate == "0123" && fuelRailSkipped {
                continue
            }
            chosen = candidate
            break
        }

        guard let pid = chosen else { return }
        let result = sendCommandSync(pid, on: transport, token: token, timeoutSec: 0.75, isAtCommand: false)
        if result.linkFailed { return }

        let kind = K10cPidCatalog.classifyResponse(result.raw, echoedCommand: pid)
        switch kind {
        case .data:
            stateLock.lock()
            let applied = K10cPidCatalog.applySinglePid(command: pid, raw: result.raw, into: &snapshot)
            let snapCopy: TelemetrySnapshot? = applied ? snapshot : nil
            stateLock.unlock()
            if pid == "0123" && applied {
                fuelRailNoDataCount = 0
            }
            if let snapCopy = snapCopy {
                emitTelemetry(snapCopy)
            }

        case .noData:
            if pid == "0123" && allowFuelRailAutoSkip {
                fuelRailNoDataCount += 1
                if fuelRailNoDataCount >= 2 {
                    fuelRailSkipped = true
                    DiagnosticBlackBox.shared.logEvent(
                        category: "OBD",
                        level: "I",
                        code: "PID_0123_SKIPPED",
                        message: "0123 (GDI Rail) omitido tras 2 NO DATA en sesión"
                    )
                }
            }

        default:
            break
        }
    }

    private enum StandbyOutcome {
        case wokeOrContinue
        case reconnectRequired
    }

    private func handleNoDataThreshold(transport: ObdTransportProtocol, token: UInt64) -> StandbyOutcome {
        let atrvResult = sendCommandSync("ATRV", on: transport, token: token, timeoutSec: 0.9, isAtCommand: true)
        if atrvResult.linkFailed {
            return .reconnectRequired
        }
        guard let volts = K10cPidCatalog.parseAtrv(atrvResult.raw) else {
            setLastError("ATRV falló tras 5 NO DATA")
            DiagnosticBlackBox.shared.logEvent(
                category: "OBD",
                level: "W",
                code: "ATRV_FAIL_STANDBY",
                message: "ATRV inválido tras 5 NO DATA; reconectando"
            )
            return .reconnectRequired
        }

        guard volts > Self.sleepMinBatteryVolts else {
            DiagnosticBlackBox.shared.logEvent(
                category: "OBD",
                level: "W",
                code: "LOW_BATT_NODATA",
                message: String(format: "5 NO DATA con batería baja (%.2f V <= 11.8 V)", volts)
            )
            waitWake(timeoutSec: 1.0)
            return .wokeOrContinue
        }

        // Enter ECU_SLEEP_STANDBY keeping socket open.
        transitionState(.ecuSleepStandby)
        stateLock.lock()
        snapshot.applyEngineSleep(atrv: volts)
        gearEstimator.reset()
        diagnostics.pollHz = 0.0
        let sleepSnap = snapshot
        let diagCopy = diagnostics
        stateLock.unlock()

        DiagnosticBlackBox.shared.logEvent(
            category: "OBD",
            level: "I",
            code: "ECU_SLEEP_ENTER",
            message: String(format: "ECU_SLEEP_STANDBY (ATRV=%.2f V > 11.8 V)", volts)
        )
        emitTelemetry(sleepSnap)
        emitDiagnostics(diagCopy)

        while shouldKeepWorking(token: token) && transport.isConnected {
            if executePendingTcmScanIfNeeded(transport: transport, token: token) {
                continue
            }
            if isPausedForDemo() {
                waitWake(timeoutSec: 0.25)
                continue
            }

            waitStandby(durationSec: Self.standbyPollIntervalSec, token: token, transport: transport)
            if !shouldKeepWorking(token: token) || !transport.isConnected {
                return .reconnectRequired
            }
            if hasPendingScan() {
                continue
            }
            if isPausedForDemo() {
                continue
            }

            let wakeResp = sendCommandSync("0100", on: transport, token: token, timeoutSec: 1.5, isAtCommand: false)
            if wakeResp.linkFailed {
                return .reconnectRequired
            }
            if K10cPidCatalog.isValidSupportedPids0100(wakeResp.raw) {
                DiagnosticBlackBox.shared.logEvent(
                    category: "OBD",
                    level: "I",
                    code: "ECU_WAKE",
                    message: "ECU activa nuevamente (0100 -> 4100...)"
                )
                // Re-calibrate BARO upon waking.
                let baroResp = sendCommandSync("0133", on: transport, token: token, timeoutSec: 1.5, isAtCommand: false)
                if !baroResp.linkFailed {
                    stateLock.lock()
                    _ = K10cPidCatalog.applySinglePid(command: "0133", raw: baroResp.raw, into: &snapshot)
                    let snapCopy = snapshot
                    stateLock.unlock()
                    emitTelemetry(snapCopy)
                }
                return .wokeOrContinue
            }

            let battResp = sendCommandSync("ATRV", on: transport, token: token, timeoutSec: 0.9, isAtCommand: true)
            if battResp.linkFailed {
                return .reconnectRequired
            }
            if let battV = K10cPidCatalog.parseAtrv(battResp.raw) {
                stateLock.lock()
                snapshot.applyEngineSleep(atrv: battV)
                let snapCopy = snapshot
                stateLock.unlock()
                emitTelemetry(snapCopy)
            } else {
                setLastError("ATRV falló en standby: '\(compactLog(battResp.raw))'")
                DiagnosticBlackBox.shared.logEvent(
                    category: "OBD",
                    level: "W",
                    code: "STANDBY_ATRV_FAIL",
                    message: "ATRV inválido en standby (\(compactLog(battResp.raw))); reconectando"
                )
                return .reconnectRequired
            }
        }

        return .reconnectRequired
    }

    // MARK: - Safe TCM 7E1 Scan Execution

    @discardableResult
    private func executePendingTcmScanIfNeeded(transport: ObdTransportProtocol, token: UInt64) -> Bool {
        stateLock.lock()
        guard let completion = pendingScanCompletion else {
            stateLock.unlock()
            return false
        }
        pendingScanCompletion = nil
        scanInProgress = true
        diagnostics.pollHz = 0.0
        let delayMs = max(20, _interCommandDelayMs)
        stateLock.unlock()

        defer {
            stateLock.lock()
            scanInProgress = false
            stateLock.unlock()
        }

        let scanner = Tcm7E1SafeScanner(commandTimeoutSec: 0.85, interCommandDelayMs: delayMs)
        let report = scanner.run { [weak self] cmd, timeout in
            guard let self = self else { return "" }
            let isAt = cmd.uppercased().hasPrefix("AT")
            let res = self.sendCommandSync(cmd, on: transport, token: token, timeoutSec: timeout, isAtCommand: isAt)
            return res.raw
        }

        DispatchQueue.main.async {
            completion(report)
        }
        return true
    }

    // MARK: - Serialized Prompt-Gated Command Runner

    private struct CommandResult {
        let raw: String
        let gotPrompt: Bool
        let rttMs: Double
        let linkFailed: Bool
    }

    private func sendCommandSync(
        _ command: String,
        on transport: ObdTransportProtocol,
        token: UInt64,
        timeoutSec: TimeInterval,
        isAtCommand: Bool
    ) -> CommandResult {
        guard shouldKeepWorking(token: token), transport.isConnected else {
            return CommandResult(raw: "", gotPrompt: false, rttMs: 0.0, linkFailed: true)
        }

        // Enforce mandatory post-prompt anti-saturation gap even before sending if needed.
        let delaySec = Double(interCommandDelayMs) / 1000.0
        if lastPromptUptime > 0.0 {
            let elapsed = ProcessInfo.processInfo.systemUptime - lastPromptUptime
            let remaining = delaySec - elapsed
            if remaining > 0.0 {
                Thread.sleep(forTimeInterval: remaining)
            }
        }

        guard let txData = "\(command)\r".data(using: .ascii) else {
            return CommandResult(raw: "", gotPrompt: false, rttMs: 0.0, linkFailed: false)
        }

        let waitSem = DispatchSemaphore(value: 0)
        rxLock.lock()
        rxBuffer.removeAll(keepingCapacity: true)
        rxSawPrompt = false
        linkLostDuringWait = false
        activeWaitSemaphore = waitSem
        rxLock.unlock()

        let txStart = ProcessInfo.processInfo.systemUptime
        let sent = transport.send(txData)
        if !sent {
            rxLock.lock()
            activeWaitSemaphore = nil
            rxLock.unlock()
            DiagnosticBlackBox.shared.logObdWire(tx: command, rx: "<TX_FAIL>", rttMs: 0.0, ok: false)
            return CommandResult(raw: "", gotPrompt: false, rttMs: 0.0, linkFailed: true)
        }

        _ = waitSem.wait(timeout: .now() + timeoutSec)
        let rttMs = (ProcessInfo.processInfo.systemUptime - txStart) * 1000.0

        rxLock.lock()
        let capturedData = rxBuffer
        rxBuffer.removeAll(keepingCapacity: true)
        let gotPrompt = rxSawPrompt
        rxSawPrompt = false
        let linkLost = linkLostDuringWait
        activeWaitSemaphore = nil
        rxLock.unlock()

        let rawString = String(decoding: capturedData, as: UTF8.self)
        let wireOk: Bool
        if isAtCommand {
            let upper = rawString.uppercased()
            wireOk = gotPrompt && !upper.contains("ERROR") && !upper.contains("?")
        } else {
            if case .data = K10cPidCatalog.classifyResponse(rawString, echoedCommand: command) {
                wireOk = true
            } else {
                wireOk = false
            }
        }

        DiagnosticBlackBox.shared.logObdWire(tx: command, rx: rawString, rttMs: rttMs, ok: wireOk)

        stateLock.lock()
        diagnostics.lastRttMs = rttMs
        let diagCopy = diagnostics
        stateLock.unlock()
        emitDiagnostics(diagCopy)

        // Mandatory post-prompt anti-saturation delay (default 18 ms) AFTER receiving '>' before next TX.
        if gotPrompt && !linkLost && shouldKeepWorking(token: token) {
            Thread.sleep(forTimeInterval: delaySec)
            lastPromptUptime = ProcessInfo.processInfo.systemUptime
        }

        let failed = linkLost || !transport.isConnected
        return CommandResult(raw: rawString, gotPrompt: gotPrompt, rttMs: rttMs, linkFailed: failed)
    }

    // MARK: - Helpers & State Emission

    private func transitionState(_ newState: ObdConnectionState, lastError: String? = nil) {
        stateLock.lock()
        let changed = (diagnostics.state != newState)
        diagnostics.state = newState
        if let lastError = lastError {
            diagnostics.lastError = lastError
        }
        let diagCopy = diagnostics
        stateLock.unlock()

        if changed {
            DiagnosticBlackBox.shared.logEvent(
                category: "OBD",
                level: "I",
                code: "STATE_\(newState.rawValue)",
                message: "Estado ELM327 -> \(newState.rawValue)"
            )
            callbackQueue.async { [weak self] in
                self?.onStateChanged?(newState)
            }
        }
        emitDiagnostics(diagCopy)
    }

    private func setConsecutiveNoData(_ count: Int) {
        stateLock.lock()
        diagnostics.consecutiveNoData = count
        let diagCopy = diagnostics
        stateLock.unlock()
        emitDiagnostics(diagCopy)
    }

    private func setLastError(_ message: String) {
        stateLock.lock()
        diagnostics.lastError = message
        let diagCopy = diagnostics
        stateLock.unlock()
        emitDiagnostics(diagCopy)
    }

    private func isPausedForDemo() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pausedForDemo
    }

    private func hasPendingScan() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingScanCompletion != nil
    }

    private func recordPollSample() {
        let now = ProcessInfo.processInfo.systemUptime
        pollTimestamps.append(now)
        let cutoff = now - 2.0
        while let first = pollTimestamps.first, first < cutoff {
            pollTimestamps.removeFirst()
        }
        let windowSec = max(0.25, min(2.0, now - (pollTimestamps.first ?? now)))
        let hz = (pollTimestamps.count >= 2) ? (Double(pollTimestamps.count) / windowSec) : 0.0

        stateLock.lock()
        diagnostics.pollHz = hz
        let diagCopy = diagnostics
        stateLock.unlock()
        emitDiagnostics(diagCopy)
    }

    private func emitTelemetry(_ snap: TelemetrySnapshot) {
        callbackQueue.async { [weak self] in
            self?.onTelemetryUpdated?(snap)
        }
    }

    private func emitDiagnostics(_ diag: ObdDiagnosticsSnapshot) {
        callbackQueue.async { [weak self] in
            self?.onDiagnosticsUpdated?(diag)
        }
    }

    private func waitWake(timeoutSec: TimeInterval) {
        _ = wakeSemaphore.wait(timeout: .now() + max(0.01, timeoutSec))
    }

    private func waitStandby(durationSec: TimeInterval, token: UInt64, transport: ObdTransportProtocol) {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.01, durationSec)
        while shouldKeepWorking(token: token) && transport.isConnected && !hasPendingScan() && !isPausedForDemo() {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0.0 {
                return
            }
            waitWake(timeoutSec: min(0.10, remaining))
        }
    }

    private func extractAdapterBanner(from raw: String) -> String {
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
        for line in lines {
            let trimmed = line
                .replacingOccurrences(of: ">", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.uppercased() == "ATZ" {
                continue
            }
            if trimmed.uppercased().contains("ELM") {
                return trimmed
            }
        }
        return compactLog(raw)
            .replacingOccurrences(of: "ATZ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func compactLog(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: ">", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clampDelayMs(_ value: Int) -> Int {
        max(minInterCommandDelayMs, min(maxInterCommandDelayMs, value))
    }
}
