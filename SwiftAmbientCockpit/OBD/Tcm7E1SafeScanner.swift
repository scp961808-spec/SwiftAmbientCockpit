import Foundation

/// Single read-only probe result from the Aisin TA6 TCM (`7E1` / `7E9`) scanner.
struct TcmScanEntry: Identifiable, Equatable {
    let id: UUID
    let command: String
    let rawResponse: String
    let status: String
}

/// Complete report returned by `Tcm7E1SafeScanner` and persisted to `Documents/Diagnostics/`.
struct TcmScanReport: Equatable {
    let timestamp: Date
    let entries: [TcmScanEntry]
    let positiveResponses: [TcmScanEntry]
    let reportFileURL: URL?
    let summaryText: String
}

/// Strictly read-only safe diagnostic scanner targeting the Aisin TF-73SC TCM (`ATSH 7E1`,
/// `ATCRA 7E9`, `ATH1`). Always restores default functional CAN framing (`ATSH 7DF`, `ATCRA`,
/// `ATH0`) inside `defer`.
final class Tcm7E1SafeScanner {
    static let setupCommands: [String] = ["ATSH 7E1", "ATCRA 7E9", "ATH1"]
    static let restoreCommands: [String] = ["ATSH 7DF", "ATCRA", "ATH0"]

    /// Strictly read-only Mode 01 / 03 / 09 / 21 / 22 sweep list.
    static let probeCommands: [String] = [
        "0100",
        "03",
        "0902",
        "2101",
        "2102",
        "2103",
        "2104",
        "2105",
        "2106",
        "2107",
        "2108",
        "2125",
        "2182",
        "2185",
        "221017",
        "221E1C",
        "22F190"
    ]

    let commandTimeoutSec: TimeInterval
    let interCommandDelaySec: TimeInterval
    private let saveReport: Bool

    init(
        commandTimeoutSec: TimeInterval = 0.85,
        interCommandDelayMs: Int = 25,
        saveReport: Bool = true
    ) {
        self.commandTimeoutSec = max(0.25, commandTimeoutSec)
        self.interCommandDelaySec = Double(max(20, interCommandDelayMs)) / 1000.0
        self.saveReport = saveReport
    }

    /// Runs the safe read-only `7E1` TCM sweep using the caller's synchronous command runner.
    /// Enforces a minimum `>= 20 ms` gap between commands and unconditionally restores
    /// `ATSH 7DF`, `ATCRA`, and `ATH0` on exit.
    func run(sendCommand: (String, TimeInterval) -> String) -> TcmScanReport {
        let timestamp = Date()
        var lastCommandEndUptime: TimeInterval = 0.0

        func spacedSend(_ command: String, timeout: TimeInterval) -> String {
            if lastCommandEndUptime > 0.0 {
                let elapsed = ProcessInfo.processInfo.systemUptime - lastCommandEndUptime
                let remaining = interCommandDelaySec - elapsed
                if remaining > 0.0 {
                    Thread.sleep(forTimeInterval: remaining)
                }
            }
            let response = sendCommand(command, timeout)
            lastCommandEndUptime = ProcessInfo.processInfo.systemUptime
            return response
        }

        DiagnosticBlackBox.shared.logEvent(
            category: "SCAN",
            level: "I",
            code: "TCM_7E1_START",
            message: "Iniciando escaneo solo lectura TCM 7E1 (\(Self.probeCommands.count) sondas)"
        )

        var entries: [TcmScanEntry] = []
        entries.reserveCapacity(Self.probeCommands.count)

        defer {
            for restoreCmd in Self.restoreCommands {
                let resp = spacedSend(restoreCmd, timeout: max(0.5, commandTimeoutSec))
                DiagnosticBlackBox.shared.logEvent(
                    category: "SCAN",
                    level: "D",
                    code: "TCM_7E1_RESTORE",
                    message: "\(restoreCmd) -> \(compactForLog(resp))"
                )
            }
        }

        for setupCmd in Self.setupCommands {
            let resp = spacedSend(setupCmd, timeout: max(0.5, commandTimeoutSec))
            DiagnosticBlackBox.shared.logEvent(
                category: "SCAN",
                level: "D",
                code: "TCM_7E1_SETUP",
                message: "\(setupCmd) -> \(compactForLog(resp))"
            )
        }

        for cmd in Self.probeCommands {
            let raw = spacedSend(cmd, timeout: commandTimeoutSec)
            let cleanedRaw = compactForLog(raw)
            let status = classifyTcmResponse(command: cmd, raw: raw)
            entries.append(
                TcmScanEntry(
                    id: UUID(),
                    command: cmd,
                    rawResponse: cleanedRaw,
                    status: status
                )
            )
        }

        let positives = entries.filter { $0.status == "POSITIVE" }
        let summaryText: String
        if positives.isEmpty {
            summaryText = "TCM 7E1: 0/\(entries.count) respuestas positivas (sin soporte directo)"
        } else {
            let cmds = positives.map(\.command).joined(separator: ", ")
            summaryText = "TCM 7E1: \(positives.count)/\(entries.count) positivas [\(cmds)]"
        }

        var reportURL: URL? = nil
        if saveReport, let json = encodeReportJSON(
            timestamp: timestamp,
            entries: entries,
            positives: positives,
            summaryText: summaryText
        ) {
            reportURL = DiagnosticBlackBox.shared.saveScanReport(json: json, prefix: "tcm_7e1_scan")
        }

        DiagnosticBlackBox.shared.logEvent(
            category: "SCAN",
            level: "I",
            code: "TCM_7E1_DONE",
            message: summaryText
        )

        return TcmScanReport(
            timestamp: timestamp,
            entries: entries,
            positiveResponses: positives,
            reportFileURL: reportURL,
            summaryText: summaryText
        )
    }

    private func classifyTcmResponse(command: String, raw: String) -> String {
        switch K10cPidCatalog.classifyResponse(raw, echoedCommand: command) {
        case .noData:
            return "NO_DATA"
        case .unableToConnect:
            return "UNABLE_TO_CONNECT"
        case .busy:
            return "BUSY"
        case .error:
            return "ERROR"
        case .data(let hex):
            let serviceHex = String(command.uppercased().prefix(2))
            guard let serviceByte = UInt8(serviceHex, radix: 16) else {
                return "UNKNOWN_DATA"
            }
            let positiveServiceHex = String(format: "%02X", serviceByte &+ 0x40)
            let negativePrefixHex = "7F" + serviceHex

            let payload = stripTcmHeaderIfPresent(hex)
            if payload.hasPrefix(negativePrefixHex) {
                return "NEGATIVE_7F"
            }
            if payload.hasPrefix(positiveServiceHex) {
                return "POSITIVE"
            }
            // Handle ISO-TP first frame with `7E9 10 LL <service+0x40>...`
            if hex.hasPrefix("7E910"), hex.count >= 9 {
                let firstFramePayload = String(hex.dropFirst(7))
                if firstFramePayload.hasPrefix(negativePrefixHex) {
                    return "NEGATIVE_7F"
                }
                if firstFramePayload.hasPrefix(positiveServiceHex) {
                    return "POSITIVE"
                }
            }
            return "UNKNOWN_DATA"
        }
    }

    private func stripTcmHeaderIfPresent(_ hex: String) -> String {
        if hex.hasPrefix("7E9"), hex.count >= 7 {
            // Single frame: 7E9 <PCI_LEN> <DATA...>
            return String(hex.dropFirst(5))
        }
        return hex
    }

    private func compactForLog(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: ">", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func encodeReportJSON(
        timestamp: Date,
        entries: [TcmScanEntry],
        positives: [TcmScanEntry],
        summaryText: String
    ) -> String? {
        let iso = ISO8601DateFormatter()
        let obj: [String: Any] = [
            "timestamp": iso.string(from: timestamp),
            "targetHeader": "7E1",
            "rxFilter": "7E9",
            "readOnly": true,
            "totalProbes": entries.count,
            "positiveCount": positives.count,
            "summaryText": summaryText,
            "entries": entries.map { entry in
                [
                    "id": entry.id.uuidString,
                    "command": entry.command,
                    "rawResponse": entry.rawResponse,
                    "status": entry.status
                ]
            }
        ]
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(
                  withJSONObject: obj,
                  options: [.prettyPrinted, .sortedKeys]
              ) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
