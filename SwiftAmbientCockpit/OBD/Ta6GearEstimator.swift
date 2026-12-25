import Foundation

/// Software gear estimator calibrated for the 2020 Suzuki Swift Boosterjet 1.0L Turbo
/// paired with the **Aisin TA6 (TF-73SC)** 6-speed torque-converter automatic transmission
/// on factory `185/55 R16` tires.
final class Ta6GearEstimator {
    /// Exact Aisin TF-73SC forward gear ratios (1st through 6th).
    static let gearRatios: [Double] = [4.666, 2.533, 1.555, 1.135, 0.859, 0.685]
    /// Final drive ratio for the Swift K10C + TA6 transaxle.
    static let finalDrive: Double = 3.501
    /// Rolling circumference in meters for `185/55 R16`.
    static let wheelCircumferenceM: Double = 1.916

    /// Relative ratio tolerance for torque-converter slip in 1st–2nd gear.
    static let lowGearTolerance: Double = 0.25
    /// Relative ratio tolerance for torque-converter slip / lockup in 3rd–6th gear.
    static let highGearTolerance: Double = 0.16
    /// Number of consecutive matching samples required before switching displayed gear.
    static let debounceSamples: Int = 3

    private(set) var currentGear: Int? = nil
    private var pendingGear: Int? = nil
    private var pendingCount: Int = 0
    private var lastDisplay: String = "--"

    /// Computes implied gearbox ratio from engine RPM and wheel speed (km/h).
    func impliedGearRatio(rpm: Double, vssKmh: Double) -> Double? {
        guard vssKmh > 2.0, rpm >= 500.0, rpm.isFinite, vssKmh.isFinite else {
            return nil
        }
        return ((rpm * 60.0 * Self.wheelCircumferenceM) / (vssKmh * 1000.0)) / Self.finalDrive
    }

    /// Updates gear estimate with 3-sample hysteresis debounce.
    ///
    /// - Returns: `"P/N"` when stopped (`vssKmh <= 2.0`), `"D1".."D6"` (or `"M1".."M6"` in Sport mode)
    ///   once debounced, or previous display / `"--"` while transitioning or out of tolerance.
    func update(rpm: Double, vssKmh: Double, isSportMode: Bool = false) -> String {
        if vssKmh <= 2.0 || !vssKmh.isFinite {
            currentGear = nil
            pendingGear = nil
            pendingCount = 0
            lastDisplay = "P/N"
            return "P/N"
        }

        guard let implied = impliedGearRatio(rpm: rpm, vssKmh: vssKmh),
              let matchedGear = matchNearestGear(impliedRatio: implied) else {
            pendingGear = nil
            pendingCount = 0
            if let gear = currentGear {
                lastDisplay = formatGear(gear, isSportMode: isSportMode)
            }
            return lastDisplay
        }

        if matchedGear == currentGear {
            pendingGear = nil
            pendingCount = 0
            lastDisplay = formatGear(matchedGear, isSportMode: isSportMode)
            return lastDisplay
        }

        if matchedGear == pendingGear {
            pendingCount += 1
        } else {
            pendingGear = matchedGear
            pendingCount = 1
        }

        if pendingCount >= Self.debounceSamples {
            currentGear = matchedGear
            pendingGear = nil
            pendingCount = 0
            lastDisplay = formatGear(matchedGear, isSportMode: isSportMode)
            return lastDisplay
        }

        if let gear = currentGear {
            lastDisplay = formatGear(gear, isSportMode: isSportMode)
        }
        return lastDisplay
    }

    /// Clears all committed and pending gear debounce history.
    func reset() {
        currentGear = nil
        pendingGear = nil
        pendingCount = 0
        lastDisplay = "--"
    }

    private func matchNearestGear(impliedRatio: Double) -> Int? {
        var bestGear: Int? = nil
        var bestRelativeError = Double.greatestFiniteMagnitude

        for (index, ratio) in Self.gearRatios.enumerated() {
            let gearNumber = index + 1
            let tolerance = (gearNumber <= 2) ? Self.lowGearTolerance : Self.highGearTolerance
            let relError = abs(impliedRatio - ratio) / ratio
            if relError <= tolerance && relError < bestRelativeError {
                bestRelativeError = relError
                bestGear = gearNumber
            }
        }
        return bestGear
    }

    private func formatGear(_ gear: Int, isSportMode: Bool) -> String {
        let prefix = isSportMode ? "M" : "D"
        return "\(prefix)\(gear)"
    }
}
