import Foundation
import XCTest
@testable import SwiftAmbientCockpit

/// Thread-safe mock OBD2 transport used to exercise `Elm327Engine` deterministically
/// without requiring physical BTstack, TCP, or CoreBluetooth hardware.
private final class MockObdTransport: ObdTransportProtocol {
    let kind: ObdTransportKind = .btstack

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connected
    }

    var onConnected: (() -> Void)?
    var onDataReceived: ((Data) -> Void)?
    var onConnectionLost: ((String) -> Void)?
    var onStatusLog: ((String) -> Void)?

    private let lock = NSLock()
    private let mockQueue = DispatchQueue(label: "com.swiftambient.tests.mockobd")
    private var connected = false
    private var generation: UInt64 = 0
    private var lastPromptSentAt: TimeInterval = 0.0

    var responder: (String) -> String = { cmd in
        switch cmd {
        case "ATZ": return "ELM327 v1.5\r>"
        case "ATRV": return "12.9V\r>"
        case "0133": return "41334E\r>"
        case "010C1": return "410C0FA0\r>" // 1000 rpm
        case "010B": return "410B4E\r>"    // 78 kPa (0.00 bar)
        case "010D": return "410D00\r>"    // 0 km/h
        case "0100": return "4100BE3EA813\r>"
        default:
            if cmd.hasPrefix("AT") { return "OK\r>" }
            return "NO DATA\r>"
        }
    }

    var onCommandSent: ((Int, [String]) -> Void)?
    var onConnectInvoked: ((Int) -> Void)?

    private(set) var sentCommands: [String] = []
    private(set) var interCommandGapsSec: [TimeInterval] = []
    private(set) var connectCount: Int = 0

    func connect() {
        lock.lock()
        generation &+= 1
        let gen = generation
        connectCount += 1
        let currentConnectCount = connectCount
        connected = true
        lastPromptSentAt = 0.0
        let hook = onConnectInvoked
        lock.unlock()

        hook?(currentConnectCount)
        mockQueue.async { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let stillValid = (self.generation == gen && self.connected)
            let callback = self.onConnected
            self.lock.unlock()
            if stillValid {
                callback?()
            }
        }
    }

    func disconnect() {
        lock.lock()
        generation &+= 1
        connected = false
        lastPromptSentAt = 0.0
        lock.unlock()
    }

    func send(_ data: Data) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let rawCmd = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        lock.lock()
        guard connected else {
            lock.unlock()
            return false
        }
        let gen = generation
        if lastPromptSentAt > 0.0 {
            interCommandGapsSec.append(now - lastPromptSentAt)
        }
        sentCommands.append(rawCmd)
        let cmdSnapshot = sentCommands
        let count = sentCommands.count
        let reply = responder(rawCmd)
        let hook = onCommandSent
        lock.unlock()

        hook?(count, cmdSnapshot)

        mockQueue.asyncAfter(deadline: .now() + .milliseconds(2)) { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let stillValid = (self.generation == gen && self.connected)
            if stillValid && reply.contains(">") {
                self.lastPromptSentAt = ProcessInfo.processInfo.systemUptime
            }
            let rxCallback = self.onDataReceived
            self.lock.unlock()
            if stillValid, let payload = reply.data(using: .utf8) {
                rxCallback?(payload)
            }
        }
        return true
    }

    func simulateConnectionLost(_ reason: String) {
        lock.lock()
        generation &+= 1
        connected = false
        lastPromptSentAt = 0.0
        let lostCallback = onConnectionLost
        lock.unlock()
        lostCallback?(reason)
    }

    func recordedGaps() -> [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return interCommandGapsSec
    }

    func recordedCommands() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return sentCommands
    }
}

final class SwiftAmbientCockpitTests: XCTestCase {

    // MARK: - Elm327Engine & Real Wire Log Fixes

    func testInitSequenceMultiPidDisabledAndAntiSaturationDelay() {
        let mock = MockObdTransport()
        let engine = Elm327Engine(
            transport: mock,
            multiPidEnabled: false,
            interCommandDelayMs: 18,
            autoReconnect: true
        )
        defer { engine.stop() }

        XCTAssertFalse(engine.diagnosticsSnapshot().multiPidEnabled)
        XCTAssertEqual(engine.diagnosticsSnapshot().interCommandDelayMs, 18)

        // Verify lower clamp floor protects ELM327 v1.5 clones from UART overrun.
        let clampedEngine = Elm327Engine(
            transport: MockObdTransport(),
            multiPidEnabled: false,
            interCommandDelayMs: 5,
            autoReconnect: false
        )
        XCTAssertEqual(clampedEngine.interCommandDelayMs, 15)

        let reachedLoop = expectation(description: "Init sequence + fast loop commands sent")
        let gate = NSLock()
        var fulfilled = false
        mock.onCommandSent = { count, _ in
            gate.lock()
            defer { gate.unlock() }
            if !fulfilled && count >= 14 {
                fulfilled = true
                reachedLoop.fulfill()
            }
        }

        engine.start()
        wait(for: [reachedLoop], timeout: 5.0)

        let commands = mock.recordedCommands()
        let expectedInit = [
            "ATZ", "ATE0", "ATL0", "ATS0", "ATH0",
            "ATSP6", "ATAT1", "ATST19", "ATCAF1",
            "ATRV", "0133"
        ]
        XCTAssertGreaterThanOrEqual(commands.count, expectedInit.count + 3)
        XCTAssertEqual(Array(commands.prefix(expectedInit.count)), expectedInit)

        // Individual fast-loop PIDs only (never multi-PID batched command).
        XCTAssertFalse(commands.contains("010C0B0D"))
        XCTAssertFalse(commands.contains("010C0B0D11"))
        XCTAssertTrue(commands.contains("010C1"))
        XCTAssertTrue(commands.contains("010B"))
        XCTAssertTrue(commands.contains("010D"))

        // Mandatory anti-saturation delay >= 15 ms after receiving '>'.
        let gaps = mock.recordedGaps()
        XCTAssertGreaterThanOrEqual(gaps.count, 10)
        for (idx, gap) in gaps.enumerated() {
            XCTAssertGreaterThanOrEqual(
                gap,
                0.015,
                "Inter-command gap #\(idx) was \(gap * 1000.0) ms (< 15 ms)"
            )
        }
    }

    func testMapBoostLiveUpdatesWithAltitudeCompensation() throws {
        let mock = MockObdTransport()
        mock.responder = { cmd in
            switch cmd {
            case "ATZ": return "ELM327 v1.5\r>"
            case "ATRV": return "14.1V\r>"
            case "0133": return "41334E\r>"   // BARO = 78 kPa (CDMX)
            case "010C1": return "410C1F40\r>" // RPM = 2000
            case "010B": return "410BB2\r>"    // MAP = 178 kPa -> +1.00 bar boost
            case "010D": return "410D3C\r>"    // VSS = 60 km/h
            default:
                if cmd.hasPrefix("AT") { return "OK\r>" }
                return "NO DATA\r>"
            }
        }

        let engine = Elm327Engine(
            transport: mock,
            multiPidEnabled: false,
            interCommandDelayMs: 18,
            autoReconnect: true
        )
        defer { engine.stop() }

        let gotLiveBoost = expectation(description: "Received live 010B MAP/Boost update")
        let gate = NSLock()
        var fulfilled = false
        var liveSnap: TelemetrySnapshot?

        engine.onTelemetryUpdated = { snap in
            gate.lock()
            defer { gate.unlock() }
            if !fulfilled,
               let boost = snap.boostBar,
               let map = snap.mapKpa,
               abs(map - 178.0) < 0.01,
               abs(boost - 1.00) < 0.001 {
                fulfilled = true
                liveSnap = snap
                gotLiveBoost.fulfill()
            }
        }

        engine.start()
        wait(for: [gotLiveBoost], timeout: 5.0)

        let snap = try XCTUnwrap(liveSnap)
        XCTAssertEqual(snap.baroKpa, 78.0, accuracy: 0.01)
        XCTAssertTrue(snap.baroCalibrated)
        XCTAssertEqual(snap.mapKpa ?? -1.0, 178.0, accuracy: 0.01)
        XCTAssertEqual(snap.boostBar ?? -99.0, 1.00, accuracy: 0.001)
        XCTAssertFalse(snap.isDemoMode)

        // Direct TelemetrySnapshot helper validation.
        var manual = TelemetrySnapshot()
        manual.updateBaro(78.0)
        manual.updateMap(178.0)
        XCTAssertEqual(manual.boostBar ?? -99.0, 1.00, accuracy: 0.001)
        XCTAssertEqual(manual.peakBoostBar, 1.00, accuracy: 0.001)
        manual.updateBaro(101.0)
        XCTAssertEqual(manual.boostBar ?? -99.0, 0.77, accuracy: 0.001)
    }

    func testDemoToRealPurgeAndPauseForDemo() {
        var demoSnap = TelemetrySnapshot()
        demoSnap.isDemoMode = true
        demoSnap.rpm = 3200.0
        demoSnap.speedKmh = 68.0
        demoSnap.updateBaro(78.0)
        demoSnap.updateMap(163.0)
        demoSnap.atfTempC = 42.3
        demoSnap.gearDisplay = "D1"
        demoSnap.purgeForRealSession()

        XCTAssertNil(demoSnap.atfTempC)
        XCTAssertNil(demoSnap.boostBar)
        XCTAssertNil(demoSnap.mapKpa)
        XCTAssertNil(demoSnap.rpm)
        XCTAssertNil(demoSnap.speedKmh)
        XCTAssertEqual(demoSnap.gearDisplay, "--")
        XCTAssertFalse(demoSnap.isDemoMode)

        let mock = MockObdTransport()
        let engine = Elm327Engine(
            transport: mock,
            multiPidEnabled: false,
            interCommandDelayMs: 18,
            autoReconnect: true
        )
        defer { engine.stop() }

        let gotStreaming = expectation(description: "Engine streaming before Demo pause")
        let gate = NSLock()
        var streamFulfilled = false
        engine.onStateChanged = { state in
            if state == .streaming {
                gate.lock()
                if !streamFulfilled {
                    streamFulfilled = true
                    gotStreaming.fulfill()
                }
                gate.unlock()
            }
        }

        engine.start()
        wait(for: [gotStreaming], timeout: 5.0)

        engine.setPausedForDemo(true)
        XCTAssertEqual(engine.diagnosticsSnapshot().pollHz, 0.0, accuracy: 0.001)

        var purgedCallbackSnap: TelemetrySnapshot?
        let purgeLock = NSLock()
        engine.onTelemetryUpdated = { snap in
            purgeLock.lock()
            if snap.gearDisplay == "--" && snap.atfTempC == nil && snap.boostBar == nil {
                purgedCallbackSnap = snap
            }
            purgeLock.unlock()
        }
        engine.prepareForRealSessionPurge()

        let current = engine.currentTelemetrySnapshot()
        XCTAssertNil(current.atfTempC)
        XCTAssertNil(current.boostBar)
        XCTAssertEqual(current.gearDisplay, "--")
        XCTAssertFalse(current.isDemoMode)
        purgeLock.lock()
        let capturedPurge = purgedCallbackSnap
        purgeLock.unlock()
        XCTAssertNotNil(capturedPurge)
        XCTAssertNil(capturedPurge?.atfTempC)
        XCTAssertNil(capturedPurge?.boostBar)
        XCTAssertEqual(capturedPurge?.gearDisplay, "--")

        engine.setPausedForDemo(false)
    }

    func testFiveNoDataWithHealthyAtrvEntersEcuSleepStandby() {
        let mock = MockObdTransport()
        mock.responder = { cmd in
            switch cmd {
            case "ATZ": return "ELM327 v1.5\r>"
            case "ATRV": return "12.9V\r>"
            case "0133": return "41334E\r>"
            default:
                if cmd.hasPrefix("AT") { return "OK\r>" }
                return "NO DATA\r>"
            }
        }

        let engine = Elm327Engine(
            transport: mock,
            multiPidEnabled: false,
            interCommandDelayMs: 18,
            autoReconnect: true
        )
        defer { engine.stop() }

        let enteredSleep = expectation(description: "Entered .ecuSleepStandby after 5x NO DATA + ATRV 12.9V")
        let sleepTelemetryApplied = expectation(description: "applyEngineSleep snapshot emitted")
        let gate = NSLock()
        var sleepStateFulfilled = false
        var sleepSnapFulfilled = false
        var capturedSleepSnap: TelemetrySnapshot?

        engine.onStateChanged = { state in
            if state == .ecuSleepStandby {
                gate.lock()
                if !sleepStateFulfilled {
                    sleepStateFulfilled = true
                    enteredSleep.fulfill()
                }
                gate.unlock()
            }
        }
        engine.onTelemetryUpdated = { snap in
            gate.lock()
            defer { gate.unlock() }
            if !sleepSnapFulfilled && snap.gearDisplay == "P/N" && snap.rpm == 0.0 && snap.speedKmh == 0.0 {
                sleepSnapFulfilled = true
                capturedSleepSnap = snap
                sleepTelemetryApplied.fulfill()
            }
        }

        engine.start()
        wait(for: [enteredSleep, sleepTelemetryApplied], timeout: 5.0)

        let snap = capturedSleepSnap ?? engine.currentTelemetrySnapshot()
        XCTAssertEqual(snap.rpm ?? -1.0, 0.0, accuracy: 0.01)
        XCTAssertEqual(snap.speedKmh ?? -1.0, 0.0, accuracy: 0.01)
        XCTAssertNil(snap.mapKpa)
        XCTAssertNil(snap.boostBar)
        XCTAssertNil(snap.atfTempC)
        XCTAssertEqual(snap.gearDisplay, "P/N")
        XCTAssertEqual(snap.atrvBatteryV ?? 0.0, 12.9, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(engine.diagnosticsSnapshot().consecutiveNoData, 5)
    }

    func testReconnectUnderTwoSecondsAfterConnectionLost() {
        let mock = MockObdTransport()
        let engine = Elm327Engine(
            transport: mock,
            multiPidEnabled: false,
            interCommandDelayMs: 18,
            autoReconnect: true
        )
        defer { engine.stop() }

        let streamingInitial = expectation(description: "Initial stream started")
        let sawReconnecting = expectation(description: "Transitioned to .reconnecting")
        let secondConnect = expectation(description: "Reconnect invoked in < 2s")

        let gate = NSLock()
        var initialDone = false
        var reconnectStateDone = false
        var secondConnectDone = false
        var lostAt: TimeInterval = 0.0
        var reconnectAt: TimeInterval = 0.0

        engine.onStateChanged = { state in
            gate.lock()
            if state == .streaming && !initialDone {
                initialDone = true
                gate.unlock()
                streamingInitial.fulfill()
                return
            }
            if state == .reconnecting && !reconnectStateDone {
                reconnectStateDone = true
                gate.unlock()
                sawReconnecting.fulfill()
                return
            }
            gate.unlock()
        }

        mock.onConnectInvoked = { count in
            guard count >= 2 else { return }
            gate.lock()
            if !secondConnectDone {
                secondConnectDone = true
                reconnectAt = ProcessInfo.processInfo.systemUptime
                gate.unlock()
                secondConnect.fulfill()
                return
            }
            gate.unlock()
        }

        engine.start()
        wait(for: [streamingInitial], timeout: 5.0)

        gate.lock()
        lostAt = ProcessInfo.processInfo.systemUptime
        gate.unlock()
        mock.simulateConnectionLost("bt socket closed, read return: 0 (EOF)")

        wait(for: [sawReconnecting, secondConnect], timeout: 3.0)

        let elapsed = reconnectAt - lostAt
        XCTAssertLessThan(elapsed, 2.0, "Expected reconnect attempt < 2.0s, took \(elapsed)s")
        XCTAssertGreaterThanOrEqual(engine.diagnosticsSnapshot().reconnectCount, 1)
        XCTAssertGreaterThanOrEqual(engine.diagnosticsSnapshot().socketRxCloses, 1)
    }

    // MARK: - Ta6GearEstimator (Aisin TF-73SC)

    func testTa6GearEstimatorAllGearsSportStoppedAndReset() {
        let estimator = Ta6GearEstimator()
        let vssByGear: [Double] = [18.0, 34.0, 52.0, 70.0, 92.0, 115.0]

        func rpmForGear(index: Int, vssKmh: Double) -> Double {
            (Ta6GearEstimator.gearRatios[index] * Ta6GearEstimator.finalDrive * vssKmh * 1000.0)
                / (Ta6GearEstimator.wheelCircumferenceM * 60.0)
        }

        XCTAssertEqual(estimator.update(rpm: 780.0, vssKmh: 0.0, isSportMode: false), "P/N")

        var prevDisplay = "P/N"
        for i in 0..<6 {
            let vss = vssByGear[i]
            let rpm = rpmForGear(index: i, vssKmh: vss)
            let expected = "D\(i + 1)"

            // Samples 1 and 2 must hold prior label (3-sample hysteresis debounce).
            XCTAssertEqual(estimator.update(rpm: rpm, vssKmh: vss, isSportMode: false), prevDisplay)
            XCTAssertEqual(estimator.update(rpm: rpm, vssKmh: vss, isSportMode: false), prevDisplay)
            let committed = estimator.update(rpm: rpm, vssKmh: vss, isSportMode: false)
            XCTAssertEqual(committed, expected)
            prevDisplay = committed
        }

        // Sport mode switches displayed prefix from D to M.
        let vss4 = 70.0
        let rpm4 = rpmForGear(index: 3, vssKmh: vss4)
        _ = estimator.update(rpm: rpm4, vssKmh: vss4, isSportMode: true)
        _ = estimator.update(rpm: rpm4, vssKmh: vss4, isSportMode: true)
        XCTAssertEqual(estimator.update(rpm: rpm4, vssKmh: vss4, isSportMode: true), "M4")

        // Reset clears committed gear state back to "--".
        estimator.reset()
        XCTAssertNil(estimator.currentGear)
        XCTAssertEqual(estimator.update(rpm: rpm4, vssKmh: vss4, isSportMode: false), "--")
    }

    // MARK: - K10cPidCatalog & TelemetrySnapshot

    func testK10cPidCatalogDecodingAndSanitization() {
        XCTAssertEqual(K10cPidCatalog.normalizeCommand("010C1"), "010C")
        XCTAssertEqual(K10cPidCatalog.normalizeCommand("0101"), "0101")
        XCTAssertEqual(K10cPidCatalog.parseAtrv("ATRV\r12.9V\r>"), 12.9)
        XCTAssertNil(K10cPidCatalog.parseAtrv("NO DATA"))

        XCTAssertEqual(
            K10cPidCatalog.classifyResponse("SEARCHING...\r7E8 04 41 0C 0C 80\r>", echoedCommand: "010C1"),
            .data("7E804410C0C80")
        )
        XCTAssertEqual(K10cPidCatalog.classifyResponse("NO DATA\r>"), .noData)
        XCTAssertEqual(K10cPidCatalog.classifyResponse("UNABLE TO CONNECT\r>"), .unableToConnect)
        XCTAssertEqual(K10cPidCatalog.classifyResponse("BUS BUSY\r>"), .busy)
        XCTAssertEqual(K10cPidCatalog.classifyResponse("CAN ERROR\r>"), .error)

        var snap = TelemetrySnapshot()
        XCTAssertTrue(K10cPidCatalog.applySinglePid(command: "0133", raw: "41334E\r>", into: &snap))
        XCTAssertTrue(K10cPidCatalog.applySinglePid(command: "010B", raw: "410BB2\r>", into: &snap))
        XCTAssertEqual(snap.boostBar ?? -99.0, 1.00, accuracy: 0.001)

        snap.applyEngineSleep(atrv: 12.9)
        XCTAssertEqual(snap.rpm ?? -1.0, 0.0, accuracy: 0.01)
        XCTAssertEqual(snap.speedKmh ?? -1.0, 0.0, accuracy: 0.01)
        XCTAssertNil(snap.boostBar)
        XCTAssertEqual(snap.gearDisplay, "P/N")
        XCTAssertEqual(snap.atrvBatteryV ?? 0.0, 12.9, accuracy: 0.01)
    }

    // MARK: - CockpitAccentPreset (Display-Only Dial Accents)

    func testCockpitAccentPresetsAndHaloScaling() {
        let presets = CockpitAccentPreset.curated
        XCTAssertEqual(presets.count, 6)
        XCTAssertEqual(presets.first?.name, "Rojo Sport")
        XCTAssertEqual(presets.first?.r, 225)
        XCTAssertEqual(presets.first?.g, 29)
        XCTAssertEqual(presets.first?.b, 36)

        for (idx, preset) in presets.enumerated() {
            XCTAssertEqual(preset.id, idx)
            let rgb = preset.rgbTuple
            let halo = preset.haloTuple
            XCTAssertLessThanOrEqual(halo.0, rgb.0)
            XCTAssertLessThanOrEqual(halo.1, rgb.1)
            XCTAssertLessThanOrEqual(halo.2, rgb.2)
        }
    }

    // MARK: - CriticallyDampedSmoother (60 FPS Zero-Overshoot Needles)

    func testCriticallyDampedSmootherZeroOvershoot() {
        var rpm = CriticallyDampedSmoother(initialValue: 0.0, omega: 20.0, minValue: 0.0, maxValue: 7500.0)
        rpm.setTarget(6000.0)

        var previous = rpm.value
        for _ in 0..<120 {
            let current = rpm.step(dt: 1.0 / 60.0)
            XCTAssertGreaterThanOrEqual(current, previous - 1e-6, "RPM needle must not oscillate backwards")
            XCTAssertLessThanOrEqual(current, 6000.0 + 1e-6, "RPM needle must never overshoot target")
            previous = current
        }
        XCTAssertEqual(rpm.value, 6000.0, accuracy: 0.5)

        var boost = CriticallyDampedSmoother(initialValue: -0.5, omega: 18.0, minValue: -1.0, maxValue: 1.5)
        boost.setTarget(1.0)
        for _ in 0..<120 {
            let current = boost.step(dt: 1.0 / 60.0)
            XCTAssertLessThanOrEqual(current, 1.0 + 1e-6, "Boost needle must never overshoot target")
        }
        XCTAssertEqual(boost.value, 1.0, accuracy: 0.002)

        boost.snap(to: 0.0)
        XCTAssertEqual(boost.value, 0.0, accuracy: 1e-6)
        XCTAssertEqual(boost.velocity, 0.0, accuracy: 1e-6)
        XCTAssertTrue(boost.isSettled)
    }
}
