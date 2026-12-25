import Foundation

/// Immutable-friendly telemetry snapshot for the 2020 Suzuki Swift Boosterjet 1.0L Turbo
/// (K10C / Bosch MED17.9.63) + Aisin TA6 (TF-73SC).
///
/// Every dynamic sensor is Optional so missing/unsupported values cleanly render as "--"
/// instead of leaking stale demo values or fabricated defaults.
struct TelemetrySnapshot: Equatable {
    // Fast loop (010C1, 010B, 010D)
    var rpm: Double? = nil
    var speedKmh: Double? = nil
    var mapKpa: Double? = nil
    /// Barometric reference (PID 0133). Defaulted to ~78 kPa for CDMX until calibrated.
    var baroKpa: Double = 78.0
    var baroCalibrated: Bool = false
    var boostBar: Double? = nil
    var peakBoostBar: Double = 0.0

    // Secondary rotation (0105, 010F, 0142, 0111, 0104, 010E, 0110, 0106, 0107, 0123)
    var tpsPercent: Double? = nil
    var engineLoadPercent: Double? = nil
    var timingAdvanceDeg: Double? = nil
    var mafGramsPerSec: Double? = nil
    var coolantTempC: Double? = nil
    var intakeAirTempC: Double? = nil
    var controlVoltageV: Double? = nil
    var atrvBatteryV: Double? = nil
    var stftPercent: Double? = nil
    var ltftPercent: Double? = nil
    var fuelRailMpa: Double? = nil

    // Optional / Demo-only unless 7E1 probe confirms live support
    var atfTempC: Double? = nil
    var gearDisplay: String = "--"
    var isSportMode: Bool = false

    // Status & metadata
    var milOn: Bool = false
    var dtcCount: Int = 0
    var isDemoMode: Bool = false
    var lastUpdateUptime: TimeInterval = 0.0

    /// Updates MAP (kPa) and computes altitude-compensated Turbo Boost:
    /// `boostBar = (mapKpa - baroKpa) / 100.0`
    mutating func updateMap(_ map: Double) {
        mapKpa = map
        let boost = (map - baroKpa) / 100.0
        boostBar = boost
        if boost > peakBoostBar {
            peakBoostBar = boost
        }
    }

    /// Updates BARO (PID 0133) within sane physical range and recomputes boost if MAP exists.
    mutating func updateBaro(_ baro: Double) {
        guard baro >= 50.0 && baro <= 115.0 else { return }
        baroKpa = baro
        baroCalibrated = true
        if let map = mapKpa {
            boostBar = (map - baroKpa) / 100.0
        }
    }

    /// Purges all dynamic telemetry (especially Demo residuals like `atfTempC = 42.3` or `D1`)
    /// immediately before switching to a live ELM327 session.
    mutating func purgeForRealSession() {
        rpm = nil
        speedKmh = nil
        mapKpa = nil
        baroCalibrated = false
        boostBar = nil
        peakBoostBar = 0.0
        tpsPercent = nil
        engineLoadPercent = nil
        timingAdvanceDeg = nil
        mafGramsPerSec = nil
        coolantTempC = nil
        intakeAirTempC = nil
        controlVoltageV = nil
        stftPercent = nil
        ltftPercent = nil
        fuelRailMpa = nil
        atfTempC = nil
        gearDisplay = "--"
        isSportMode = false
        milOn = false
        dtcCount = 0
        isDemoMode = false
        lastUpdateUptime = 0.0
    }

    /// Applies engine-off standby reading while preserving `ATRV` live battery voltage.
    mutating func applyEngineSleep(atrv: Double) {
        rpm = 0.0
        speedKmh = 0.0
        mapKpa = nil
        boostBar = nil
        gearDisplay = "P/N"
        atfTempC = nil
        atrvBatteryV = atrv
        lastUpdateUptime = ProcessInfo.processInfo.systemUptime
    }
}
