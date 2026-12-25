import SwiftUI
import UIKit
import Combine

/// Persisted OBD2 connection and ELM327 v1.5 tuning settings edited inside `DebugConsoleView`.
struct CockpitConnectionConfig: Equatable {
    var transportKind: ObdTransportKind = .btstack
    var elmMacAddress: String = "AA:BB:CC:11:22:33"
    var rfcommChannel: Int = 1
    var elmPin: String = "1234"
    var btstackUseTcpDaemon: Bool = false
    var btstackTcpHost: String = "127.0.0.1"
    var btstackTcpPort: Int = 13333
    var tcpHost: String = "192.168.0.10"
    var tcpPort: Int = 35000
    var bleNameHint: String = ""
    var interCommandDelayMs: Int = 18
    var multiPidEnabled: Bool = false
}

/// Active tab/focus presented inside `DebugConsoleView`.
enum DebugConsoleTab: String, CaseIterable, Identifiable {
    case connection
    case diagnostics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .connection: return "Conexión"
        case .diagnostics: return "Diagnóstico"
        }
    }
}

/// Central coordinator bridging ELM327 v1.5, BTstack/TCP/BLE transports, K10C+TA6 demo simulator,
/// and the decoupled 60 FPS `CockpitClusterUIView` for iPad Air 3 (2224x1668 @ 60 Hz).
///
/// Pure digital instrument cluster: zero external LED BLE hardware or radio contention.
final class CockpitStore: ObservableObject {
    // MARK: - UserDefaults Keys
    private enum Keys {
        static let transportKind = "cockpit.transportKind"
        static let elmMacAddress = "cockpit.elmMacAddress"
        static let rfcommChannel = "cockpit.rfcommChannel"
        static let elmPin = "cockpit.elmPin"
        static let btstackUseTcpDaemon = "cockpit.btstackUseTcpDaemon"
        static let btstackTcpHost = "cockpit.btstackTcpHost"
        static let btstackTcpPort = "cockpit.btstackTcpPort"
        static let tcpHost = "cockpit.tcpHost"
        static let tcpPort = "cockpit.tcpPort"
        static let bleNameHint = "cockpit.bleNameHint"
        static let interCommandDelayMs = "cockpit.interCommandDelayMs"
        static let multiPidEnabled = "cockpit.multiPidEnabled"
        static let accentPresetIndex = "cockpit.accentPresetIndex"
        static let screenBrightness = "cockpit.screenBrightness"
        static let cockpitStyle = "cockpit.cockpitStyle"
    }

    // MARK: - Throttled SwiftUI Published State
    @Published var connectionConfig: CockpitConnectionConfig
    @Published var accentPresetIndex: Int
    @Published var screenBrightness: Double
    @Published var cockpitStyle: CockpitStyle
    @Published var isDemoMode: Bool = false
    @Published var thermalWarningActive: Bool = false

    @Published var obdDiagnostics: ObdDiagnosticsSnapshot = ObdDiagnosticsSnapshot()
    @Published var currentFps: Double = 60.0
    @Published var btstackInstalled: Bool = false

    @Published var isDebugSheetPresented: Bool = false
    @Published var debugSheetTab: DebugConsoleTab = .diagnostics
    @Published var recentEvents: [DiagEvent] = []

    @Published var isTcmScanning: Bool = false
    @Published var tcmScanStatus: String = "Listo para barrido seguro solo lectura (ATSH 7E1 / ATCRA 7E9)."
    @Published var lastTcmReport: TcmScanReport? = nil

    // MARK: - Engines & Transports
    let elmEngine: Elm327Engine
    private(set) var demoSimulator: K10cTa6DemoSimulator!

    private let btstackTransport: BTstackTransport
    private let tcpTransport: TcpObdTransport
    private var bleTransport: BleObdTransport

    // Direct reference to the 60 FPS cluster view (decoupled from SwiftUI @Published updates)
    private weak var clusterView: CockpitClusterUIView?

    // Thread-safe shared telemetry state
    private let dataLock = NSLock()
    private var latestTelemetry = TelemetrySnapshot()
    private var latestFpsAtomic: Double = 60.0
    private var latestObdDiag = ObdDiagnosticsSnapshot()
    private var demoModeFlag: Bool = false

    // Maintenance timer (2 Hz)
    private var housekeepingTimer: Timer?
    private var hasStarted = false

    private let defaults: UserDefaults

    var activePreset: CockpitAccentPreset {
        let presets = CockpitAccentPreset.curated
        let idx = max(0, min(presets.count - 1, accentPresetIndex))
        return presets[idx]
    }

    var accentColor: Color {
        if cockpitStyle == .minimalNocturno {
            return Color(red: 215/255, green: 16/255, blue: 12/255)
        }
        return activePreset.swiftUIColor
    }

    var effectiveAccentBytes: (UInt8, UInt8, UInt8) {
        if cockpitStyle == .minimalNocturno {
            return (215, 16, 12)
        }
        return activePreset.rgbTuple
    }

    var effectiveHaloBytes: (UInt8, UInt8, UInt8) {
        if cockpitStyle == .minimalNocturno {
            return (155, 12, 9)
        }
        return activePreset.haloTuple
    }

    init(userDefaults: UserDefaults = .standard) {
        self.defaults = userDefaults

        let cfg = Self.loadConfig(from: userDefaults)
        self.connectionConfig = cfg

        let savedPreset = userDefaults.integer(forKey: Keys.accentPresetIndex)
        let presetIdx = (savedPreset >= 0 && savedPreset < CockpitAccentPreset.curated.count) ? savedPreset : 0
        self.accentPresetIndex = presetIdx

        let rawBright = userDefaults.object(forKey: Keys.screenBrightness) as? Double ?? 0.80
        self.screenBrightness = min(max(rawBright, 0.15), 1.0)

        let styleRaw = userDefaults.string(forKey: Keys.cockpitStyle) ?? CockpitStyle.suzukiSportOemPlus.rawValue
        self.cockpitStyle = CockpitStyle(rawValue: styleRaw) ?? .suzukiSportOemPlus

        self.btstackInstalled = BTstackTransport.isBTstackAvailableOnDevice()

        // Build OBD2 transports
        self.btstackTransport = BTstackTransport(
            macAddress: cfg.elmMacAddress,
            rfcommChannel: UInt8(min(max(cfg.rfcommChannel, 1), 30)),
            pin: cfg.elmPin,
            useTcpDaemon: cfg.btstackUseTcpDaemon,
            tcpHost: cfg.btstackTcpHost,
            tcpPort: UInt16(min(max(cfg.btstackTcpPort, 1), 65535))
        )
        self.tcpTransport = TcpObdTransport(
            host: cfg.tcpHost,
            port: UInt16(min(max(cfg.tcpPort, 1), 65535))
        )
        let trimmedHint = cfg.bleNameHint.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bleTransport = BleObdTransport(
            targetPeripheralNameHint: trimmedHint.isEmpty ? nil : trimmedHint
        )

        let initialTransport: ObdTransportProtocol
        switch cfg.transportKind {
        case .btstack: initialTransport = btstackTransport
        case .tcp: initialTransport = tcpTransport
        case .ble: initialTransport = bleTransport
        }

        self.elmEngine = Elm327Engine(
            transport: initialTransport,
            multiPidEnabled: cfg.multiPidEnabled,
            interCommandDelayMs: cfg.interCommandDelayMs,
            autoReconnect: true
        )

        self.demoSimulator = K10cTa6DemoSimulator { [weak self] snapshot in
            self?.handleIncomingTelemetry(snapshot, fromDemo: true)
        }

        wireCallbacks()
        self.obdDiagnostics = elmEngine.diagnosticsSnapshot()
        self.latestObdDiag = obdDiagnostics
    }

    deinit {
        housekeepingTimer?.invalidate()
        demoSimulator.stop()
        elmEngine.stop()
    }

    // MARK: - Lifecycle

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        guard !hasStarted else { return }
        hasStarted = true

        btstackInstalled = BTstackTransport.isBTstackAvailableOnDevice()
        DiagnosticBlackBox.shared.logEvent(
            category: "APP",
            level: "I",
            code: "COCKPIT_START",
            message: "Swift Cockpit iPad Air 3 iniciado (solo tablero, BTstack=\(btstackInstalled ? "Sí" : "No"), tx=\(connectionConfig.transportKind.rawValue))"
        )

        elmEngine.start()
        startTimers()
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            UIApplication.shared.isIdleTimerDisabled = true
            startTimers()
        case .background:
            housekeepingTimer?.invalidate()
            housekeepingTimer = nil
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    /// Attaches the 60 FPS `CockpitClusterUIView` for direct telemetry/status updates without SwiftUI diffs.
    func attachClusterView(_ view: CockpitClusterUIView) {
        clusterView = view
        let snap = currentTelemetry()
        let obd = currentObdDiag()
        view.setStyle(cockpitStyle)
        view.updateTelemetry(snap)
        view.updateStatus(
            obdState: obd.state,
            transportKind: obd.transportKind,
            obdHz: obd.pollHz,
            obdRttMs: obd.lastRttMs,
            btstackInstalled: btstackInstalled
        )
        pushAccentToCluster(view)
    }

    func recordFpsSample(_ fps: Double) {
        guard fps.isFinite else { return }
        dataLock.lock()
        latestFpsAtomic = fps
        dataLock.unlock()
    }

    func currentTelemetry() -> TelemetrySnapshot {
        dataLock.lock()
        defer { dataLock.unlock() }
        return latestTelemetry
    }

    // MARK: - User Actions (Dock & Gestures)

    func cycleAccentPreset() {
        accentPresetIndex = (accentPresetIndex + 1) % CockpitAccentPreset.curated.count
        defaults.set(accentPresetIndex, forKey: Keys.accentPresetIndex)
        if let view = clusterView {
            pushAccentToCluster(view)
        }
        DiagnosticBlackBox.shared.logEvent(
            category: "UI",
            level: "I",
            code: "ACCENT",
            message: "Acento tablero: \(activePreset.name)"
        )
    }

    func setScreenBrightness(_ value: Double) {
        let clamped = min(max(value, 0.15), 1.0)
        screenBrightness = clamped
        defaults.set(clamped, forKey: Keys.screenBrightness)
        UIScreen.main.brightness = CGFloat(effectiveTargetScreenBrightness())
    }

    func resetPeakBoost() {
        dataLock.lock()
        latestTelemetry.peakBoostBar = max(0.0, latestTelemetry.boostBar ?? 0.0)
        let updated = latestTelemetry
        dataLock.unlock()
        clusterView?.resetPeakBoost()
        clusterView?.updateTelemetry(updated)
    }

    func toggleCockpitStyle() {
        setCockpitStyle(cockpitStyle.toggled)
    }

    func setCockpitStyle(_ newStyle: CockpitStyle) {
        cockpitStyle = newStyle
        defaults.set(newStyle.rawValue, forKey: Keys.cockpitStyle)
        if let view = clusterView {
            view.setStyle(newStyle)
            pushAccentToCluster(view)
        }
        DiagnosticBlackBox.shared.logEvent(
            category: "UI",
            level: "I",
            code: "STYLE",
            message: "Estilo cluster: \(newStyle.displayName)"
        )
    }

    func toggleDemoMode() {
        setDemoMode(!isDemoMode)
    }

    func setDemoMode(_ enable: Bool) {
        guard enable != isDemoMode else { return }

        if enable {
            elmEngine.setPausedForDemo(true)
            var clean = TelemetrySnapshot()
            clean.isDemoMode = true
            dataLock.lock()
            demoModeFlag = true
            latestTelemetry = clean
            dataLock.unlock()
            isDemoMode = true
            clusterView?.updateTelemetry(clean)
            demoSimulator.start()
        } else {
            demoSimulator.stop()
            dataLock.lock()
            demoModeFlag = false
            dataLock.unlock()
            isDemoMode = false
            // Purge Demo residuals (ATF 42.3°C, D1, peak boost) immediately before live OBD2!
            elmEngine.prepareForRealSessionPurge()
            var purged = TelemetrySnapshot()
            purged.purgeForRealSession()
            dataLock.lock()
            latestTelemetry = purged
            dataLock.unlock()
            clusterView?.updateTelemetry(purged)
            elmEngine.setPausedForDemo(false)
        }

        refreshDiagnosticsNow()
    }

    func openDebugSheet(tab: DebugConsoleTab) {
        debugSheetTab = tab
        btstackInstalled = BTstackTransport.isBTstackAvailableOnDevice()
        recentEvents = DiagnosticBlackBox.shared.recentEvents(limit: 60)
        refreshDiagnosticsNow()
        isDebugSheetPresented = true
    }

    // MARK: - Settings & Reconnect

    func applyConnectionConfigAndReconnect(_ newConfig: CockpitConnectionConfig) {
        var sanitized = newConfig
        sanitized.elmMacAddress = sanitized.elmMacAddress.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if sanitized.elmMacAddress.isEmpty { sanitized.elmMacAddress = "AA:BB:CC:11:22:33" }
        sanitized.rfcommChannel = min(max(sanitized.rfcommChannel, 1), 30)
        sanitized.elmPin = sanitized.elmPin.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.elmPin.isEmpty { sanitized.elmPin = "1234" }
        sanitized.btstackTcpHost = sanitized.btstackTcpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.btstackTcpHost.isEmpty { sanitized.btstackTcpHost = "127.0.0.1" }
        sanitized.btstackTcpPort = min(max(sanitized.btstackTcpPort, 1), 65535)
        sanitized.tcpHost = sanitized.tcpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.tcpHost.isEmpty { sanitized.tcpHost = "192.168.0.10" }
        sanitized.tcpPort = min(max(sanitized.tcpPort, 1), 65535)
        sanitized.bleNameHint = sanitized.bleNameHint.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.interCommandDelayMs = min(max(sanitized.interCommandDelayMs, 15), 30)

        connectionConfig = sanitized
        saveConfig(sanitized)

        // Update transport backends
        btstackTransport.updateTarget(
            macAddress: sanitized.elmMacAddress,
            rfcommChannel: UInt8(sanitized.rfcommChannel),
            pin: sanitized.elmPin,
            useTcpDaemon: sanitized.btstackUseTcpDaemon,
            tcpHost: sanitized.btstackTcpHost,
            tcpPort: UInt16(sanitized.btstackTcpPort)
        )
        tcpTransport.updateEndpoint(
            host: sanitized.tcpHost,
            port: UInt16(sanitized.tcpPort)
        )
        bleTransport = BleObdTransport(
            targetPeripheralNameHint: sanitized.bleNameHint.isEmpty ? nil : sanitized.bleNameHint
        )

        // Update ELM327 tuning
        elmEngine.multiPidEnabled = sanitized.multiPidEnabled
        elmEngine.interCommandDelayMs = sanitized.interCommandDelayMs

        let chosen: ObdTransportProtocol
        switch sanitized.transportKind {
        case .btstack: chosen = btstackTransport
        case .tcp: chosen = tcpTransport
        case .ble: chosen = bleTransport
        }

        if !isDemoMode {
            elmEngine.prepareForRealSessionPurge()
            var purged = TelemetrySnapshot()
            purged.purgeForRealSession()
            dataLock.lock()
            latestTelemetry = purged
            dataLock.unlock()
            clusterView?.updateTelemetry(purged)
        }

        elmEngine.switchTransport(chosen)
        elmEngine.start()

        DiagnosticBlackBox.shared.logEvent(
            category: "CFG",
            level: "I",
            code: "APPLY_RECONNECT",
            message: "Aplicado \(sanitized.transportKind.rawValue), delay=\(sanitized.interCommandDelayMs)ms, multiPid=\(sanitized.multiPidEnabled)"
        )
        refreshDiagnosticsNow()
        recentEvents = DiagnosticBlackBox.shared.recentEvents(limit: 60)
    }

    // MARK: - Safe 7E1 TCM Scan

    func runSafeTcm7E1Scan() {
        guard !isTcmScanning else { return }
        guard !isDemoMode else {
            tcmScanStatus = "Desactiva el modo DEMO antes de escanear el TCM real (7E1)."
            return
        }

        isTcmScanning = true
        lastTcmReport = nil
        tcmScanStatus = "Ejecutando barrido solo lectura ATSH 7E1 / ATCRA 7E9..."

        elmEngine.runSafeTcm7E1Scan { [weak self] report in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isTcmScanning = false
                self.lastTcmReport = report
                self.tcmScanStatus = report.summaryText
                self.recentEvents = DiagnosticBlackBox.shared.recentEvents(limit: 60)
            }
        }
    }

    func refreshDiagnosticsNow() {
        let obd = elmEngine.diagnosticsSnapshot()
        dataLock.lock()
        latestObdDiag = obd
        let fps = latestFpsAtomic
        dataLock.unlock()

        obdDiagnostics = obd
        currentFps = fps
        btstackInstalled = BTstackTransport.isBTstackAvailableOnDevice()
        clusterView?.updateStatus(
            obdState: obd.state,
            transportKind: obd.transportKind,
            obdHz: obd.pollHz,
            obdRttMs: obd.lastRttMs,
            btstackInstalled: btstackInstalled
        )
        if isDebugSheetPresented {
            recentEvents = DiagnosticBlackBox.shared.recentEvents(limit: 60)
        }
    }

    // MARK: - Internal Wiring & Timers

    private func wireCallbacks() {
        elmEngine.onTelemetryUpdated = { [weak self] snapshot in
            self?.handleIncomingTelemetry(snapshot, fromDemo: false)
        }

        elmEngine.onDiagnosticsUpdated = { [weak self] diag in
            guard let self = self else { return }
            self.dataLock.lock()
            self.latestObdDiag = diag
            self.dataLock.unlock()

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.clusterView?.updateStatus(
                    obdState: diag.state,
                    transportKind: diag.transportKind,
                    obdHz: diag.pollHz,
                    obdRttMs: diag.lastRttMs,
                    btstackInstalled: self.btstackInstalled
                )
            }
        }

        elmEngine.onStateChanged = { [weak self] newState in
            guard let self = self else { return }
            DiagnosticBlackBox.shared.logEvent(
                category: "OBD",
                level: "I",
                code: "STATE",
                message: "OBD estado -> \(newState.rawValue)"
            )
            DispatchQueue.main.async { [weak self] in
                self?.refreshDiagnosticsNow()
            }
        }
    }

    private func handleIncomingTelemetry(_ snapshot: TelemetrySnapshot, fromDemo: Bool) {
        dataLock.lock()
        let activeDemo = demoModeFlag
        if (!fromDemo && activeDemo) || (fromDemo && !activeDemo) {
            dataLock.unlock()
            return
        }
        latestTelemetry = snapshot
        dataLock.unlock()

        let ectHot = (snapshot.coolantTempC.map { $0.isFinite && $0 >= 104.0 }) ?? false
        let atfHot = (snapshot.atfTempC.map { $0.isFinite && $0 >= 120.0 }) ?? false
        let hot = ectHot || atfHot

        let updateUI = { [weak self] in
            guard let self = self else { return }
            if self.thermalWarningActive != hot {
                self.thermalWarningActive = hot
                if let view = self.clusterView {
                    self.pushAccentToCluster(view)
                }
            }
            self.clusterView?.updateTelemetry(snapshot)
        }

        if Thread.isMainThread {
            updateUI()
        } else {
            DispatchQueue.main.async(execute: updateUI)
        }
    }

    private func startTimers() {
        if housekeepingTimer == nil {
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.performHousekeeping500ms()
            }
            RunLoop.main.add(t, forMode: .common)
            housekeepingTimer = t
        }
    }

    private func pushAccentToCluster(_ view: CockpitClusterUIView) {
        view.updateAccent(
            rgb: effectiveAccentBytes,
            halo: effectiveHaloBytes,
            isNightMode: cockpitStyle == .minimalNocturno,
            thermalWarning: thermalWarningActive
        )
    }

    private func effectiveTargetScreenBrightness() -> Double {
        if cockpitStyle == .minimalNocturno {
            return min(max(0.15 + screenBrightness * 0.25, 0.15), 0.40)
        }
        return min(max(screenBrightness, 0.20), 1.0)
    }

    private func performHousekeeping500ms() {
        // 1. Gently ramp screen brightness toward user target (max +/- 0.04 per 500 ms)
        let targetBright = CGFloat(effectiveTargetScreenBrightness())
        let currentBright = UIScreen.main.brightness
        let delta = targetBright - currentBright
        if abs(delta) > 0.01 {
            let maxStep: CGFloat = 0.04
            let step = max(-maxStep, min(maxStep, delta))
            UIScreen.main.brightness = min(max(currentBright + step, 0.15), 1.0)
        }

        // 2. Log telemetry CSV at 2 Hz when live or demo data is flowing
        let snap = currentTelemetry()
        let obd = elmEngine.diagnosticsSnapshot()
        dataLock.lock()
        latestObdDiag = obd
        let fps = latestFpsAtomic
        dataLock.unlock()

        if isDemoMode || obd.state == .streaming || obd.state == .ecuSleepStandby {
            DiagnosticBlackBox.shared.logTelemetryRow(snap, fps: fps)
        }

        // 3. Push throttled @Published updates to SwiftUI
        if obdDiagnostics != obd { obdDiagnostics = obd }
        if abs(currentFps - fps) >= 0.4 { currentFps = fps }

        clusterView?.updateStatus(
            obdState: obd.state,
            transportKind: obd.transportKind,
            obdHz: obd.pollHz,
            obdRttMs: obd.lastRttMs,
            btstackInstalled: btstackInstalled
        )

        if isDebugSheetPresented {
            recentEvents = DiagnosticBlackBox.shared.recentEvents(limit: 60)
        }
    }

    private func currentObdDiag() -> ObdDiagnosticsSnapshot {
        dataLock.lock()
        defer { dataLock.unlock() }
        return latestObdDiag
    }

    // MARK: - UserDefaults Persistence

    private static func loadConfig(from defaults: UserDefaults) -> CockpitConnectionConfig {
        var cfg = CockpitConnectionConfig()
        if let kindRaw = defaults.string(forKey: Keys.transportKind),
           let kind = ObdTransportKind(rawValue: kindRaw) {
            cfg.transportKind = kind
        }
        if let mac = defaults.string(forKey: Keys.elmMacAddress), !mac.isEmpty {
            cfg.elmMacAddress = mac
        }
        if defaults.object(forKey: Keys.rfcommChannel) != nil {
            cfg.rfcommChannel = min(max(defaults.integer(forKey: Keys.rfcommChannel), 1), 30)
        }
        if let pin = defaults.string(forKey: Keys.elmPin), !pin.isEmpty {
            cfg.elmPin = pin
        }
        if defaults.object(forKey: Keys.btstackUseTcpDaemon) != nil {
            cfg.btstackUseTcpDaemon = defaults.bool(forKey: Keys.btstackUseTcpDaemon)
        }
        if let bHost = defaults.string(forKey: Keys.btstackTcpHost), !bHost.isEmpty {
            cfg.btstackTcpHost = bHost
        }
        if defaults.object(forKey: Keys.btstackTcpPort) != nil {
            let p = defaults.integer(forKey: Keys.btstackTcpPort)
            if p > 0 && p <= 65535 { cfg.btstackTcpPort = p }
        }
        if let tHost = defaults.string(forKey: Keys.tcpHost), !tHost.isEmpty {
            cfg.tcpHost = tHost
        }
        if defaults.object(forKey: Keys.tcpPort) != nil {
            let p = defaults.integer(forKey: Keys.tcpPort)
            if p > 0 && p <= 65535 { cfg.tcpPort = p }
        }
        if let hint = defaults.string(forKey: Keys.bleNameHint) {
            cfg.bleNameHint = hint
        }
        if defaults.object(forKey: Keys.interCommandDelayMs) != nil {
            cfg.interCommandDelayMs = min(max(defaults.integer(forKey: Keys.interCommandDelayMs), 15), 30)
        }
        if defaults.object(forKey: Keys.multiPidEnabled) != nil {
            cfg.multiPidEnabled = defaults.bool(forKey: Keys.multiPidEnabled)
        }
        return cfg
    }

    private func saveConfig(_ cfg: CockpitConnectionConfig) {
        defaults.set(cfg.transportKind.rawValue, forKey: Keys.transportKind)
        defaults.set(cfg.elmMacAddress, forKey: Keys.elmMacAddress)
        defaults.set(cfg.rfcommChannel, forKey: Keys.rfcommChannel)
        defaults.set(cfg.elmPin, forKey: Keys.elmPin)
        defaults.set(cfg.btstackUseTcpDaemon, forKey: Keys.btstackUseTcpDaemon)
        defaults.set(cfg.btstackTcpHost, forKey: Keys.btstackTcpHost)
        defaults.set(cfg.btstackTcpPort, forKey: Keys.btstackTcpPort)
        defaults.set(cfg.tcpHost, forKey: Keys.tcpHost)
        defaults.set(cfg.tcpPort, forKey: Keys.tcpPort)
        defaults.set(cfg.bleNameHint, forKey: Keys.bleNameHint)
        defaults.set(cfg.interCommandDelayMs, forKey: Keys.interCommandDelayMs)
        defaults.set(cfg.multiPidEnabled, forKey: Keys.multiPidEnabled)
    }
}
