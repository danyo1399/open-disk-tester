import Foundation

public enum JSONCoding {
    public static func encoder(pretty: Bool = true) -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return e
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        d.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return d
    }
}

public enum ReportFormatter {
    public static func json(_ report: RunReport) throws -> Data {
        try JSONCoding.encoder().encode(report)
    }

    public static func text(_ r: RunReport) -> String {
        var out: [String] = []
        let line = String(repeating: "═", count: 72)
        let df = ISO8601DateFormatter()
        out.append(line)
        out.append("Open Disk Tester \(r.appVersion) — Test Report")
        out.append(line)
        out.append("Drive:      \(r.configuration.driveName) (\(r.configuration.driveID))")
        if let d = r.drive {
            var parts = [d.kind.displayName, d.bus.rawValue, ByteFormat.decimal(d.capacityBytes)]
            if let m = d.model { parts.append(m) }
            if let s = d.serialNumber { parts.append("S/N \(s)") }
            out.append("            " + parts.joined(separator: " · "))
        }
        if let dir = r.configuration.testDirectory, r.configuration.stages.contains(where: { $0.requiresVolume }) {
            out.append("Test path:  \(dir)")
        }
        if let raw = r.configuration.rawDevicePath, r.configuration.requiresRoot { out.append("Device:     \(raw)") }
        out.append("Host:       \(r.hostName) — \(r.osVersion)")
        out.append("Started:    \(df.string(from: r.startedAt))   Duration: \(ByteFormat.duration(r.durationSeconds))")
        out.append("Plan:       \(r.configuration.stages.map(\.shortName).joined(separator: ", ")) · \(r.configuration.loopMode.description)")
        out.append("")
        out.append("RESULT:     \(r.verdict.title)")
        for reason in r.verdictReasons { out.append("            \(reason)") }
        out.append("Passes:     \(r.passesCompleted) completed, \(r.passesFailed) failed\(r.stoppedByUser ? " (stopped by user)" : "")")
        let errors = (r.totalIssueCounts["error"] ?? 0) + (r.totalIssueCounts["fatal"] ?? 0)
        out.append("Issues:     \(errors) errors, \(r.totalIssueCounts["warning"] ?? 0) warnings")
        out.append("")

        if let h = r.diagnosticsAfter ?? r.diagnosticsBefore {
            out.append("── Health ──────────────────────────────────────────────────────────────")
            out.append("SMART: \(h.smartStatus.rawValue)\(h.smartSource.map { " (via \($0))" } ?? "") · Grade: \(h.grade.rawValue)")
            if let t = h.temperatureCelsius { out.append("Temperature: \(t) °C") }
            if let p = h.powerOnHours { out.append("Power-on hours: \(p)") }
            for f in h.findings where f.severity >= .warning {
                out.append("  [\(f.severity.rawValue.uppercased())] \(f.title)\(f.detail.isEmpty ? "" : " – \(f.detail)")")
            }
            out.append("")
        }

        for p in r.passes {
            out.append("── Pass \(p.pass): \(p.status.symbol) \(p.status.rawValue.uppercased()) (\(ByteFormat.duration(p.durationSeconds))) ──")
            for s in p.stages {
                out.append("  \(s.status.symbol) \(s.stage.displayName) — \(s.status.rawValue), \(ByteFormat.duration(s.durationSeconds))")
                var io: [String] = []
                if s.bytesWritten > 0 { io.append("written \(ByteFormat.string(s.bytesWritten))") }
                if s.bytesRead > 0 { io.append("read \(ByteFormat.string(s.bytesRead))") }
                if s.bytesVerified > 0 { io.append("verified \(ByteFormat.string(s.bytesVerified))") }
                if !io.isEmpty { out.append("      " + io.joined(separator: ", ")) }
                for m in s.metrics { out.append("      \(m.name): \(m.value)") }
                if let l = s.writeLatency, l.count > 0 { out.append("      write latency: \(l.oneLine)") }
                if let l = s.readLatency, l.count > 0 { out.append("      read latency:  \(l.oneLine)") }
                if let l = s.syncLatency, l.count > 0 { out.append("      flush latency: \(l.oneLine)") }
                if !s.badSectors.isEmpty {
                    let shown = s.badSectors.prefix(20).map(String.init).joined(separator: ", ")
                    out.append("      bad sectors (LBA): \(shown)\(s.badSectors.count > 20 ? " … (\(s.badSectors.count) total)" : "")")
                }
                for n in s.notes { out.append("      note: \(n)") }
            }
            for f in p.diagnosticsFindings { out.append("  ! \(f)") }
        }

        if !r.issues.isEmpty {
            out.append("")
            out.append("── Issues (\(r.issues.count) shown) ─────────────────────────────────────")
            for i in r.issues.sorted(by: { $0.severity > $1.severity }) {
                var s = "  [\(i.severity.rawValue.uppercased())] pass \(i.pass)"
                if let st = i.stage { s += " · \(st.shortName)" }
                s += ": \(i.message)"
                out.append(s)
            }
        }
        out.append(line)
        return out.joined(separator: "\n")
    }
}
