import Foundation

/// 15 Hz realistic simulator of a 2020 Suzuki Swift Boosterjet 1.0L Turbo
/// (K10C / Bosch MED17.9.63) + Aisin TA6 (TF-73SC) drive cycle at CDMX altitude (`BARO = 78 kPa`).
///
/// `atfTempC` is populated strictly inside Demo mode (`isDemoMode = true`).
final class K10cTa6DemoSimulator {
    private let onSnapshot: (TelemetrySnapshot) -> Void
    private let timerQueue = DispatchQueue(label: "com.swiftambient.demo.sim", qos: .userInteractive)
    private let stateLock = NSLock()
    private var timer: DispatchSourceTimer?
    private var running: Bool = false
    private var startUptime: TimeInterval = 0.0
    private var peakBoostBar: Double = 0.0

    private let cycleDurationSec: Double = 48.0
    private let baroKpa: Double = 78.0
    private let tickIntervalSec: Double = 1.0 / 15.0

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    init(onSnapshot: @escaping (TelemetrySnapshot) -> Void) {
        self.onSnapshot = onSnapshot
    }

    deinit {
        stop()
    }

    func start() {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }
        running = true
        startUptime = ProcessInfo.processInfo.systemUptime
        peakBoostBar = 0.0

        let source = DispatchSource.makeTimerSource(queue: timerQueue)
        source.schedule(deadline: .now(), repeating: tickIntervalSec, leeway: .milliseconds(4))
        source.setEventHandler { [weak self] in
            self?.emitFrame()
        }
        timer = source
        stateLock.unlock()

        source.resume()
        DiagnosticBlackBox.shared.logEvent(
            category: "SIM",
            level: "I",
            code: "DEMO_START",
            message: "Simulador K10C+TA6 iniciado (15 Hz, BARO 78.0 kPa)"
        )
    }

    func stop() {
        stateLock.lock()
        let wasRunning = running
        running = false
        let existingTimer = timer
        timer = nil
        stateLock.unlock()

        existingTimer?.cancel()
        if wasRunning {
            DiagnosticBlackBox.shared.logEvent(
                category: "SIM",
                level: "I",
                code: "DEMO_STOP",
                message: "Simulador K10C+TA6 detenido"
            )
        }
    }

    private func emitFrame() {
        let now = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        guard running else {
            stateLock.unlock()
            return
        }
        let elapsed = max(0.0, now - startUptime)
        let currentPeak = peakBoostBar
        stateLock.unlock()

        let phaseT = elapsed.truncatingRemainder(dividingBy: cycleDurationSec)
        var snapshot = buildSnapshot(phaseT: phaseT, elapsedTotal: elapsed, now: now, priorPeak: currentPeak)

        stateLock.lock()
        guard running else {
            stateLock.unlock()
            return
        }
        if snapshot.peakBoostBar > peakBoostBar {
            peakBoostBar = snapshot.peakBoostBar
        } else {
            snapshot.peakBoostBar = peakBoostBar
        }
        stateLock.unlock()

        onSnapshot(snapshot)
    }

    private func buildSnapshot(
        phaseT: Double,
        elapsedTotal: Double,
        now: TimeInterval,
        priorPeak: Double
    ) -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        snap.isDemoMode = true
        snap.updateBaro(baroKpa)
        snap.peakBoostBar = priorPeak
        snap.lastUpdateUptime = now

        let speedKmh: Double
        let targetBoostBar: Double
        let tpsPct: Double
        let loadPct: Double
        let isDecel: Bool
        let gearIndex: Int // 0 = P/N, 1..6 = D1..D6
        let extraSlipRpm: Double

        if phaseT < 5.0 {
            // Phase 1: Warmup idle in P/N.
            speedKmh = 0.0
            gearIndex = 0
            let wave = sin(phaseT * 2.1) * 18.0
            extraSlipRpm = 0.0
            snap.rpm = max(740.0, 825.0 - phaseT * 10.0 + wave)
            targetBoostBar = -0.46 + sin(phaseT * 1.4) * 0.02
            tpsPct = 12.2 + sin(phaseT * 1.1) * 0.3
            loadPct = 21.5 + sin(phaseT * 1.7) * 1.2
            isDecel = false
        } else if phaseT < 24.0 {
            // Phase 2: Spirited D1 -> D6 pull with peak boost up to +0.95 bar.
            let u = (phaseT - 5.0) / 19.0
            speedKmh = accelCurve(u: u) * 124.0
            gearIndex = selectUpshiftGear(speedKmh: speedKmh)
            // Boost builds rapidly in D2/D3/D4, peaking cleanly at +0.95 bar.
            let boostEnvelope: Double
            if u < 0.08 {
                boostEnvelope = -0.10 + (u / 0.08) * 0.45
            } else if u < 0.35 {
                boostEnvelope = 0.35 + ((u - 0.08) / 0.27) * 0.60 // reaches +0.95 bar
            } else if u < 0.72 {
                boostEnvelope = 0.95 - ((u - 0.35) / 0.37) * 0.22 // +0.95 -> +0.73 bar
            } else {
                boostEnvelope = 0.73 - ((u - 0.72) / 0.28) * 0.50 // +0.73 -> +0.23 bar
            }
            // Brief blow-off dips around shift boundaries.
            let shiftDip = shiftDipAmount(speedKmh: speedKmh)
            targetBoostBar = clamp(boostEnvelope - shiftDip, min: -0.25, max: 0.95)
            tpsPct = clamp(72.0 + 18.0 * sin(u * .pi) - shiftDip * 55.0, min: 18.0, max: 90.0)
            loadPct = clamp(68.0 + (targetBoostBar / 0.95) * 28.0, min: 30.0, max: 98.0)
            extraSlipRpm = (gearIndex == 1) ? 420.0 : (gearIndex == 2 ? 170.0 : 0.0)
            isDecel = false
        } else if phaseT < 32.0 {
            // Phase 3: Highway cruise in D6 (~118–124 km/h).
            let w = phaseT - 24.0
            speedKmh = 122.0 + sin(w * 0.75) * 3.0
            gearIndex = 6
            targetBoostBar = 0.12 + sin(w * 1.1) * 0.06
            tpsPct = 28.0 + sin(w * 0.9) * 3.5
            loadPct = 42.0 + sin(w * 1.0) * 5.0
            extraSlipRpm = 0.0
            isDecel = false
        } else if phaseT < 40.0 {
            // Phase 4: Closed-throttle deceleration vacuum down to -0.65 bar, downshifts D6 -> D2.
            let d = (phaseT - 32.0) / 8.0
            speedKmh = max(14.0, 122.0 * pow(1.0 - d, 1.35))
            gearIndex = selectDownshiftGear(speedKmh: speedKmh)
            // Drop sharply to -0.65 bar vacuum on lift-off.
            let vacRamp = min(1.0, d / 0.15)
            targetBoostBar = -0.10 - vacRamp * 0.55 // reaches -0.65 bar
            tpsPct = 11.8
            loadPct = 12.0 + (1.0 - vacRamp) * 14.0
            extraSlipRpm = 0.0
            isDecel = true
        } else if phaseT < 44.0 {
            // Phase 5: Braking smoothly to stop in D1 -> P/N.
            let b = (phaseT - 40.0) / 4.0
            speedKmh = max(0.0, 14.0 * (1.0 - b))
            gearIndex = speedKmh <= 2.0 ? 0 : 1
            targetBoostBar = speedKmh <= 2.0 ? -0.47 : -0.58 + b * 0.11
            tpsPct = 11.8
            loadPct = speedKmh <= 2.0 ? 20.5 : 15.0
            extraSlipRpm = 0.0
            isDecel = speedKmh > 2.0
        } else {
            // Phase 6: Post-pull idle cool-down in P/N.
            let c = phaseT - 44.0
            speedKmh = 0.0
            gearIndex = 0
            snap.rpm = 770.0 + sin(c * 2.0) * 14.0
            targetBoostBar = -0.47 + sin(c * 1.2) * 0.015
            tpsPct = 12.0
            loadPct = 20.5 + sin(c * 1.5) * 1.0
            extraSlipRpm = 0.0
            isDecel = false
        }

        snap.speedKmh = speedKmh
        if gearIndex == 0 {
            snap.gearDisplay = "P/N"
            if snap.rpm == nil {
                snap.rpm = 780.0
            }
        } else {
            snap.gearDisplay = "D\(gearIndex)"
            let ratio = Ta6GearEstimator.gearRatios[gearIndex - 1]
            let computedRpm = ((speedKmh * 1000.0) * Ta6GearEstimator.finalDrive * ratio)
                / (60.0 * Ta6GearEstimator.wheelCircumferenceM)
            snap.rpm = clamp(computedRpm + extraSlipRpm, min: 760.0, max: 5850.0)
        }

        let mapKpa = clamp(baroKpa + targetBoostBar * 100.0, min: 13.0, max: 173.0)
        snap.updateMap(mapKpa)

        snap.tpsPercent = tpsPct
        snap.engineLoadPercent = loadPct

        let rpm = snap.rpm ?? 800.0
        // Ignition timing retards under high boost and advances during cruise / lift-off.
        if isDecel {
            snap.timingAdvanceDeg = 22.0 + sin(phaseT * 1.7) * 2.0
        } else if targetBoostBar > 0.3 {
            snap.timingAdvanceDeg = clamp(14.0 - (targetBoostBar - 0.3) * 14.0, min: 4.5, max: 15.0)
        } else {
            snap.timingAdvanceDeg = 16.0 + (rpm / 6000.0) * 14.0
        }

        // Physical speed-density MAF approximation for 1.0L 3-cyl K10C.
        let mafApprox = (rpm * mapKpa) / 14500.0
        snap.mafGramsPerSec = clamp(mafApprox, min: 1.9, max: 76.0)

        // Realistic thermals warming smoothly during demo session.
        let warmupProgress = min(1.0, elapsedTotal / 120.0)
        snap.coolantTempC = 82.0 + warmupProgress * 8.0 + sin(phaseT * 0.25) * 1.2
        snap.intakeAirTempC = 26.5 + warmupProgress * 4.5 + max(0.0, targetBoostBar) * 6.0
        snap.controlVoltageV = 13.95 + sin(phaseT * 0.9) * 0.12
        snap.atrvBatteryV = 14.12 + sin(phaseT * 0.7) * 0.10
        snap.stftPercent = isDecel ? 0.0 : sin(phaseT * 1.3) * 2.3
        snap.ltftPercent = 0.8
        snap.fuelRailMpa = clamp(4.0 + max(0.0, targetBoostBar) * 14.5 + (tpsPct / 100.0) * 1.8, min: 3.5, max: 20.0)

        // ATF temperature is simulated ONLY in Demo mode.
        snap.atfTempC = 42.3 + warmupProgress * 39.0 + sin(phaseT * 0.12) * 0.6
        snap.isSportMode = false
        snap.milOn = false
        snap.dtcCount = 0

        return snap
    }

    private func accelCurve(u: Double) -> Double {
        let clamped = clamp(u, min: 0.0, max: 1.0)
        // Smooth brisk launch tapering gently toward high speed.
        return 1.0 - pow(1.0 - clamped, 1.65)
    }

    private func selectUpshiftGear(speedKmh: Double) -> Int {
        switch speedKmh {
        case ..<24.0: return 1
        case ..<44.0: return 2
        case ..<68.0: return 3
        case ..<90.0: return 4
        case ..<110.0: return 5
        default: return 6
        }
    }

    private func selectDownshiftGear(speedKmh: Double) -> Int {
        switch speedKmh {
        case 98.0...: return 6
        case 76.0...: return 5
        case 54.0...: return 4
        case 34.0...: return 3
        case 18.0...: return 2
        default: return 1
        }
    }

    private func shiftDipAmount(speedKmh: Double) -> Double {
        let shiftPoints = [24.0, 44.0, 68.0, 90.0, 110.0]
        for pt in shiftPoints {
            let delta = abs(speedKmh - pt)
            if delta < 2.2 {
                return (1.0 - delta / 2.2) * 0.35
            }
        }
        return 0.0
    }

    private func clamp(_ value: Double, min lower: Double, max upper: Double) -> Double {
        Swift.max(lower, Swift.min(upper, value))
    }
}
