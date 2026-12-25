import Foundation

/// Structured diagnostic event stored in memory and appended to daily JSONL logs.
struct DiagEvent: Identifiable, Equatable {
    let id: UUID
    let timestampMs: Int64
    let uptimeSec: Double
    let category: String
    let level: String
    let code: String
    let message: String
    let meta: [String: String]

    var compactLine: String {
        String(format: "[%6.1fs][%@][%@/%@] %@", uptimeSec, level, category, code, message)
    }
}

/// Thread-safe Black-Box logger writing rotating files to `Documents/Diagnostics/`
/// so logs can be inspected immediately in Filza, Files app, or AirDrop.
final class DiagnosticBlackBox {
    static let shared = DiagnosticBlackBox()

    private let maxRingEvents = 500
    private let maxFileBytes: UInt64 = 5 * 1024 * 1024
    private let csvHeader = "tsMs,uptimeSec,rpm,boostBar,mapKpa,baroKpa,vssKmh,tpsPct,loadPct,ectC,iatC,voltV,atrvV,railMpa,gear,atfC,fps,demo\n"

    private let ioQueue = DispatchQueue(label: "com.swiftambient.diag.io", qos: .utility)
    private let ringLock = NSLock()
    private var ringBuffer: [DiagEvent] = []

    private let dayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd"
        return df
    }()

    private let isoFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        return df
    }()

    private let startUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private let dirURL: URL

    private init() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let diag = docs.appendingPathComponent("Diagnostics", isDirectory: true)
        if !fm.fileExists(atPath: diag.path) {
            try? fm.createDirectory(at: diag, withIntermediateDirectories: true)
        }
        dirURL = diag
        logEvent(category: "SYS", level: "I", code: "BLACKBOX_INIT", message: "Logs en \(diag.lastPathComponent)")
    }

    func diagnosticsDirectoryURL() -> URL {
        dirURL
    }

    func logEvent(
        category: String,
        level: String,
        code: String,
        message: String,
        meta: [String: String] = [:]
    ) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let uptime = ProcessInfo.processInfo.systemUptime - startUptime
        let event = DiagEvent(
            id: UUID(),
            timestampMs: nowMs,
            uptimeSec: uptime,
            category: category,
            level: level,
            code: code,
            message: message,
            meta: meta
        )

        ringLock.lock()
        if ringBuffer.count >= maxRingEvents {
            ringBuffer.removeFirst()
        }
        ringBuffer.append(event)
        ringLock.unlock()

        ioQueue.async { [weak self] in
            self?.writeJsonLine(event)
        }
    }

    func logObdWire(tx: String, rx: String, rttMs: Double, ok: Bool) {
        let ts = Date()
        let cleanedRx = rx
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = ok ? "OK" : "FAIL"
        let rttStr = String(format: "%.1f", rttMs)
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let stamp = self.isoFormatter.string(from: ts)
            let line = "\(stamp) [\(tag) \(rttStr)ms] TX='\(tx)' -> RX='\(cleanedRx)'\n"
            let url = self.dailyFile(prefix: "obd_raw_", suffix: ".log", date: ts)
            self.append(text: line, to: url)
        }
    }

    func logTelemetryRow(_ snap: TelemetrySnapshot, fps: Double) {
        let ts = Date()
        let tsMs = Int64(ts.timeIntervalSince1970 * 1000.0)
        let uptime = ProcessInfo.processInfo.systemUptime - startUptime
        func fmt(_ v: Double?, digits: Int) -> String {
            guard let v = v, v.isFinite else { return "" }
            return String(format: "%.\(digits)f", v)
        }
        let row = [
            "\(tsMs)",
            String(format: "%.2f", uptime),
            fmt(snap.rpm, digits: 0),
            fmt(snap.boostBar, digits: 2),
            fmt(snap.mapKpa, digits: 1),
            String(format: "%.1f", snap.baroKpa),
            fmt(snap.speedKmh, digits: 1),
            fmt(snap.tpsPercent, digits: 1),
            fmt(snap.engineLoadPercent, digits: 1),
            fmt(snap.coolantTempC, digits: 1),
            fmt(snap.intakeAirTempC, digits: 1),
            fmt(snap.controlVoltageV, digits: 2),
            fmt(snap.atrvBatteryV, digits: 2),
            fmt(snap.fuelRailMpa, digits: 2),
            snap.gearDisplay,
            fmt(snap.atfTempC, digits: 1),
            String(format: "%.1f", fps),
            snap.isDemoMode ? "1" : "0"
        ].joined(separator: ",") + "\n"

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let url = self.dailyFile(prefix: "telemetry_", suffix: ".csv", date: ts)
            let needsHeader = !FileManager.default.fileExists(atPath: url.path)
                || self.fileSize(at: url) == 0
            if needsHeader {
                self.append(text: self.csvHeader, to: url)
            }
            self.append(text: row, to: url)
        }
    }

    func saveScanReport(json: String, prefix: String = "tcm_7e1_scan") -> URL? {
        let now = Date()
        let day = ioQueue.sync { dayFormatter.string(from: now) }
        let suffix = Int64(now.timeIntervalSince1970) % 100000
        let url = dirURL.appendingPathComponent("\(prefix)_\(day)_\(suffix).json")
        do {
            try json.data(using: .utf8)?.write(to: url, options: .atomic)
            logEvent(category: "SCAN", level: "I", code: "REPORT_SAVED", message: "Guardado \(url.lastPathComponent)")
            return url
        } catch {
            logEvent(category: "SCAN", level: "E", code: "REPORT_FAIL", message: error.localizedDescription)
            return nil
        }
    }

    func recentEvents(limit: Int = 60) -> [DiagEvent] {
        ringLock.lock()
        defer { ringLock.unlock() }
        guard limit > 0, !ringBuffer.isEmpty else { return [] }
        return Array(ringBuffer.suffix(limit).reversed())
    }

    func exportDiagnosticBundleFiles() -> [URL] {
        ioQueue.sync {
            let fm = FileManager.default
            let snapshotURL = dirURL.appendingPathComponent("ring_snapshot.txt")
            let lines = recentEvents(limit: 200).map(\.compactLine).joined(separator: "\n")
            try? lines.data(using: .utf8)?.write(to: snapshotURL, options: .atomic)

            let contents = (try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            return contents.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
    }

    private func writeJsonLine(_ event: DiagEvent) {
        let date = Date(timeIntervalSince1970: Double(event.timestampMs) / 1000.0)
        let url = dailyFile(prefix: "events_", suffix: ".jsonl", date: date)
        var obj: [String: Any] = [
            "ts": event.timestampMs,
            "up": (event.uptimeSec * 100).rounded() / 100,
            "cat": event.category,
            "lvl": event.level,
            "code": event.code,
            "msg": event.message
        ]
        if !event.meta.isEmpty {
            obj["meta"] = event.meta
        }
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              var line = String(data: data, encoding: .utf8) else {
            return
        }
        line.append("\n")
        append(text: line, to: url)
    }

    private func dailyFile(prefix: String, suffix: String, date: Date) -> URL {
        let day = dayFormatter.string(from: date)
        let url = dirURL.appendingPathComponent("\(prefix)\(day)\(suffix)")
        rotateIfNeeded(url)
        return url
    }

    private func rotateIfNeeded(_ url: URL) {
        let size = fileSize(at: url)
        guard size > maxFileBytes else { return }
        let backup = url.appendingPathExtension("prev")
        let fm = FileManager.default
        try? fm.removeItem(at: backup)
        try? fm.moveItem(at: url, to: backup)
    }

    private func fileSize(at url: URL) -> UInt64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    private func append(text: String, to url: URL) {
        guard let data = text.data(using: .utf8) else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? data.write(to: url, options: .atomic)
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            if #available(iOS 13.4, *) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                handle.seekToEndOfFile()
                handle.write(data)
            }
        }
    }
}
