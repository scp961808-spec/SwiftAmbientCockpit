import Foundation

/// Classified outcome of an ELM327 response line/frame after sanitizing noise.
enum ElmResponseKind: Equatable {
    case data(String)
    case noData
    case unableToConnect
    case error
    case busy
}

/// OBD2 Mode 01 PID catalog, sanitizer, and decoders validated against real
/// 2020 Suzuki Swift Boosterjet 1.0L Turbo (K10C / Bosch MED17.9.63) logs.
enum K10cPidCatalog {
    /// Core AT setup commands validated from `obd_raw_20261224.log`.
    /// `ATRV` and `0133` (BARO) are executed explicitly immediately afterwards.
    static let initAtCommands: [String] = [
        "ATZ",
        "ATE0",
        "ATL0",
        "ATS0",
        "ATH0",
        "ATSP6",
        "ATAT1",
        "ATST19",
        "ATCAF1"
    ]

    /// High-priority fast-loop PIDs polled individually (never multi-PID by default).
    /// `010C1` uses single-frame hint `1` for faster Bosch MED17.9.63 RPM turnaround.
    static let fastLoopPids: [String] = [
        "010C1",
        "010B",
        "010D"
    ]

    /// Secondary PIDs interleaved one per ~400 ms so Turbo/RPM responsiveness never stalls.
    static let secondaryPids: [String] = [
        "0105", // ECT
        "010F", // IAT
        "0142", // Control module voltage
        "0111", // TPS
        "0104", // Engine load
        "010E", // Timing advance
        "0110", // MAF
        "0106", // STFT bank 1
        "0107", // LTFT bank 1
        "0123"  // GDI fuel rail gauge pressure (auto-skipped after 2 NO DATA)
    ]

    /// Normalizes a PID command by removing whitespace and stripping ELM327 single-frame
    /// response-count hints (e.g., `"010C1"` -> `"010C"`, while keeping `"0101"` intact).
    static func normalizeCommand(_ command: String) -> String {
        let cleaned = command
            .uppercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\t", with: "")
        if cleaned.count == 5,
           cleaned.hasPrefix("01"),
           let last = cleaned.last,
           last.isNumber {
            return String(cleaned.prefix(4))
        }
        return cleaned
    }

    /// Sanitizes raw ELM327 text by removing spaces, `\r`, `\n`, echoed commands,
    /// `SEARCHING...`, `BUS INIT...`, and `>` prompts, returning pure uppercase hex
    /// or a classified transport/ECU error kind.
    static func classifyResponse(_ raw: String, echoedCommand: String? = nil) -> ElmResponseKind {
        let normalizedNewlines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\0", with: "")

        let echoRaw = echoedCommand?
            .uppercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let echoBase = echoRaw.isEmpty ? "" : normalizeCommand(echoRaw)

        let lines = normalizedNewlines.split(separator: "\n", omittingEmptySubsequences: true)
        var hexAccumulator = ""
        var sawNoData = false
        var sawUnknownNonHex = false

        for rawLine in lines {
            var line = rawLine
                .uppercased()
                .replacingOccurrences(of: ">", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if line.isEmpty {
                continue
            }

            if line.hasPrefix("SEARCHING") {
                continue
            }

            if line.contains("BUS INIT") {
                if line.contains("ERROR") {
                    return .unableToConnect
                }
                if let okRange = line.range(of: "OK") {
                    line = String(line[okRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.isEmpty { continue }
                } else {
                    continue
                }
            }

            if line.contains("UNABLE TO CONNECT") {
                return .unableToConnect
            }
            if line.contains("NO DATA") {
                sawNoData = true
                continue
            }
            if line.contains("BUS BUSY") || line == "BUSY" || line.contains("BUSY ") {
                return .busy
            }
            if line.contains("CAN ERROR")
                || line.contains("BUS ERROR")
                || line.contains("DATA ERROR")
                || line.contains("BUFFER FULL")
                || line.contains("FB ERROR")
                || line.contains("RX ERROR")
                || line.contains("STOPPED")
                || line.contains("LV RESET")
                || line.contains("ACT ALERT")
                || line.contains("LP ALERT")
                || line.contains("ERROR")
                || line == "?"
                || line.contains("?") {
                return .error
            }

            var compact = line.replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "\t", with: "")

            if compact.isEmpty {
                continue
            }

            if !echoRaw.isEmpty && compact == echoRaw {
                continue
            }
            if !echoBase.isEmpty && (compact == echoBase || compact == echoBase + "1") {
                continue
            }

            // Handle clones that swallow CR after echo (e.g., "010C1410C0C80").
            if !echoRaw.isEmpty && compact.count > echoRaw.count && compact.hasPrefix(echoRaw) {
                let candidate = String(compact.dropFirst(echoRaw.count))
                if looksLikeObdResponsePrefix(candidate) {
                    compact = candidate
                }
            } else if !echoBase.isEmpty && compact.count > echoBase.count && compact.hasPrefix(echoBase) {
                let candidate = String(compact.dropFirst(echoBase.count))
                if looksLikeObdResponsePrefix(candidate) {
                    compact = candidate
                }
            }

            if isPureHex(compact) {
                hexAccumulator.append(compact)
            } else {
                sawUnknownNonHex = true
            }
        }

        if !hexAccumulator.isEmpty {
            return .data(hexAccumulator)
        }
        if sawNoData {
            return .noData
        }
        if sawUnknownNonHex {
            return .error
        }
        return .noData
    }

    /// Returns pure uppercase hex if `raw` contains valid data, or `nil` on error/no-data.
    static func sanitizeHex(_ raw: String, echoedCommand: String? = nil) -> String? {
        if case .data(let hex) = classifyResponse(raw, echoedCommand: echoedCommand) {
            return hex
        }
        return nil
    }

    /// Parses ELM327 `ATRV` battery voltage strings such as `"12.9V"`, `"13.0 V"`, `"14.2"`,
    /// or echoed `"ATRV\r12.8V\r>"`.
    static func parseAtrv(_ raw: String) -> Double? {
        let cleaned = raw
            .uppercased()
            .replacingOccurrences(of: "ATRV", with: "")
            .replacingOccurrences(of: "SEARCHING...", with: "")
            .replacingOccurrences(of: "SEARCHING", with: "")
            .replacingOccurrences(of: "OK", with: "")
            .replacingOccurrences(of: ">", with: "")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty,
              !cleaned.contains("NO DATA"),
              !cleaned.contains("ERROR"),
              !cleaned.contains("UNABLE"),
              !cleaned.contains("?") else {
            return nil
        }

        var token = ""
        var seenDecimal = false
        var started = false

        for ch in cleaned {
            if ch.isNumber {
                started = true
                token.append(ch)
            } else if ch == "." && started && !seenDecimal {
                seenDecimal = true
                token.append(ch)
            } else if started {
                break
            }
        }

        if token.hasSuffix(".") {
            token.removeLast()
        }
        guard !token.isEmpty,
              let voltage = Double(token),
              voltage.isFinite,
              voltage >= 0.0,
              voltage <= 24.0 else {
            return nil
        }
        return voltage
    }

    /// Returns `true` when `0100` returns a valid Mode 01 supported-PID bitmap (`4100...`).
    static func isValidSupportedPids0100(_ raw: String) -> Bool {
        guard case .data(let hex) = classifyResponse(raw, echoedCommand: "0100") else {
            return false
        }
        return extractMode01Payload(hex: hex, expectedPidHex: "00", minByteCount: 4) != nil
    }

    /// Decodes a single Mode 01 PID response and applies it directly into `snapshot`.
    /// Calls `snapshot.updateMap(_:)` for `010B` and `snapshot.updateBaro(_:)` for `0133`.
    /// Returns `true` only when a valid response for the requested PID was decoded.
    @discardableResult
    static func applySinglePid(
        command: String,
        raw: String,
        into snapshot: inout TelemetrySnapshot
    ) -> Bool {
        let normalized = normalizeCommand(command)
        guard normalized.count == 4, normalized.hasPrefix("01") else {
            return false
        }

        guard case .data(let hex) = classifyResponse(raw, echoedCommand: command) else {
            return false
        }

        let pidHex = String(normalized.suffix(2))
        let now = ProcessInfo.processInfo.systemUptime

        switch normalized {
        case "010C": // Engine RPM: ((A * 256) + B) / 4.0
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 2),
                  let rpm = decodeRpm(a: bytes[0], b: bytes[1]) else {
                return false
            }
            snapshot.rpm = rpm
            snapshot.lastUpdateUptime = now
            return true

        case "010B": // Intake MAP (kPa): A -> updateMap computes altitude-compensated Boost
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 1),
                  let mapKpa = decodeMapKpa(a: bytes[0]) else {
                return false
            }
            snapshot.updateMap(mapKpa)
            snapshot.lastUpdateUptime = now
            return true

        case "010D": // Vehicle speed VSS (km/h): A
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 1),
                  let vss = decodeVssKmh(a: bytes[0]) else {
                return false
            }
            snapshot.speedKmh = vss
            snapshot.lastUpdateUptime = now
            return true

        case "0133": // Absolute barometric pressure (kPa): A
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 1) else {
                return false
            }
            let baro = Double(bytes[0])
            guard baro >= 50.0 && baro <= 115.0 else { return false }
            snapshot.updateBaro(baro)
            snapshot.lastUpdateUptime = now
            return true

        case "0105": // Engine coolant temperature (°C): A - 40
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 1) else {
                return false
            }
            snapshot.coolantTempC = Double(bytes[0]) - 40.0
            snapshot.lastUpdateUptime = now
            return true

        case "010F": // Intake air temperature (°C): A - 40
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 1) else {
                return false
            }
            snapshot.intakeAirTempC = Double(bytes[0]) - 40.0
            snapshot.lastUpdateUptime = now
            return true

        case "0142": // Control module voltage (V): ((A * 256) + B) / 1000.0
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 2) else {
                return false
            }
            snapshot.controlVoltageV = (Double(bytes[0]) * 256.0 + Double(bytes[1])) / 1000.0
            snapshot.lastUpdateUptime = now
            return true

        case "0111": // Throttle position (%): A * 100 / 255
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 1) else {
                return false
            }
            snapshot.tpsPercent = Double(bytes[0]) * 100.0 / 255.0
            snapshot.lastUpdateUptime = now
            return true

        case "0104": // Calculated engine load (%): A * 100 / 255
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 1) else {
                return false
            }
            snapshot.engineLoadPercent = Double(bytes[0]) * 100.0 / 255.0
            snapshot.lastUpdateUptime = now
            return true

        case "010E": // Timing advance (deg before TDC): A / 2.0 - 64.0
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 1) else {
                return false
            }
            snapshot.timingAdvanceDeg = Double(bytes[0]) / 2.0 - 64.0
            snapshot.lastUpdateUptime = now
            return true

        case "0110": // MAF air flow rate (g/s): ((A * 256) + B) / 100.0
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 2) else {
                return false
            }
            snapshot.mafGramsPerSec = (Double(bytes[0]) * 256.0 + Double(bytes[1])) / 100.0
            snapshot.lastUpdateUptime = now
            return true

        case "0106": // Short-term fuel trim Bank 1 (%): (A - 128) * 100 / 128
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 1) else {
                return false
            }
            snapshot.stftPercent = (Double(bytes[0]) - 128.0) * 100.0 / 128.0
            snapshot.lastUpdateUptime = now
            return true

        case "0107": // Long-term fuel trim Bank 1 (%): (A - 128) * 100 / 128
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 1) else {
                return false
            }
            snapshot.ltftPercent = (Double(bytes[0]) - 128.0) * 100.0 / 128.0
            snapshot.lastUpdateUptime = now
            return true

        case "0123": // GDI fuel rail gauge pressure (MPa): ((A * 256) + B) * 0.01
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 2) else {
                return false
            }
            snapshot.fuelRailMpa = (Double(bytes[0]) * 256.0 + Double(bytes[1])) * 0.01
            snapshot.lastUpdateUptime = now
            return true

        case "0101": // MIL status & emission DTC count
            guard let bytes = extractMode01Payload(hex: hex, expectedPidHex: pidHex, minByteCount: 4) else {
                return false
            }
            snapshot.milOn = (bytes[0] & 0x80) != 0
            snapshot.dtcCount = Int(bytes[0] & 0x7F)
            snapshot.lastUpdateUptime = now
            return true

        default:
            return false
        }
    }

    static func decodeRpm(a: UInt8, b: UInt8) -> Double? {
        let rpm = (Double(a) * 256.0 + Double(b)) / 4.0
        guard rpm >= 0.0 && rpm <= 12000.0 else { return nil }
        return rpm
    }

    static func decodeMapKpa(a: UInt8) -> Double? {
        let kpa = Double(a)
        guard kpa >= 0.0 && kpa <= 300.0 else { return nil }
        return kpa
    }

    static func decodeVssKmh(a: UInt8) -> Double? {
        let kmh = Double(a)
        guard kmh >= 0.0 && kmh <= 260.0 else { return nil }
        return kmh
    }

    /// Converts an even-length uppercase hex string into raw bytes.
    static func parseBytes(fromHex hex: String) -> [UInt8] {
        let chars = Array(hex)
        guard chars.count >= 2 else { return [] }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i + 1 < chars.count {
            let pair = String([chars[i], chars[i + 1]])
            if let byte = UInt8(pair, radix: 16) {
                bytes.append(byte)
            } else {
                return []
            }
            i += 2
        }
        return bytes
    }

    /// Extracts payload data bytes following `41<PID>` (supporting an optional `7E8<PCI>`
    /// CAN header if a clone temporarily ignores `ATH0`).
    static func extractMode01Payload(
        hex: String,
        expectedPidHex: String,
        minByteCount: Int
    ) -> [UInt8]? {
        let header = "41" + expectedPidHex.uppercased()
        var candidate = hex.uppercased()

        // Reject explicit negative responses (7F 01 NRC).
        if candidate.hasPrefix("7F") {
            return nil
        }

        // If a clone left CAN headers enabled (e.g., "7E804410C0C80"), strip header + PCI byte.
        if !candidate.hasPrefix(header), candidate.hasPrefix("7E8"), candidate.count >= 9 {
            let withoutHeader = String(candidate.dropFirst(5))
            if withoutHeader.hasPrefix(header) {
                candidate = withoutHeader
            }
        }

        guard candidate.hasPrefix(header) else {
            return nil
        }

        let payloadHex = String(candidate.dropFirst(header.count))
        let requiredHexLen = minByteCount * 2
        guard payloadHex.count >= requiredHexLen else {
            return nil
        }

        let slice = String(payloadHex.prefix(requiredHexLen))
        let bytes = parseBytes(fromHex: slice)
        return bytes.count == minByteCount ? bytes : nil
    }

    private static func isPureHex(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        for scalar in value.unicodeScalars {
            let v = scalar.value
            let isDigit = (v >= 0x30 && v <= 0x39)
            let isUpperAF = (v >= 0x41 && v <= 0x46)
            if !isDigit && !isUpperAF {
                return false
            }
        }
        return true
    }

    private static func looksLikeObdResponsePrefix(_ s: String) -> Bool {
        return s.hasPrefix("41")
            || s.hasPrefix("43")
            || s.hasPrefix("49")
            || s.hasPrefix("61")
            || s.hasPrefix("62")
            || s.hasPrefix("7F")
    }
}
