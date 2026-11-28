import Foundation

public enum HealthAssessment {
    /// Evaluates a diagnostics snapshot, filling in findings and a grade.
    public static func evaluate(_ report: inout DiagnosticsReport) {
        var findings: [HealthFinding] = []

        switch report.smartStatus {
        case .failing:
            findings.append(HealthFinding(.fatal, "SMART status: FAILING",
                                          "The drive reports that it is failing or about to fail. Back up your data immediately and replace the drive."))
        case .passing:
            findings.append(HealthFinding(.info, "SMART status: verified", "The drive's own self-assessment reports no failure."))
        case .notSupported:
            findings.append(HealthFinding(.info, "SMART not available",
                                          "This drive or its enclosure does not expose SMART data to macOS. USB enclosures and network shares usually do not. Surface and data-integrity tests are the best way to verify it."))
        case .unknown:
            break
        }

        if let n = report.nvme {
            for w in n.criticalWarningDescriptions {
                findings.append(HealthFinding(.error, "NVMe critical warning", "The controller reports that \(w)."))
            }
            if n.availableSpareThresholdPercent > 0 && n.availableSparePercent <= n.availableSpareThresholdPercent {
                findings.append(HealthFinding(.error, "Spare blocks exhausted",
                                              "Available spare is \(n.availableSparePercent)% (threshold \(n.availableSpareThresholdPercent)%)."))
            } else if n.availableSparePercent < 50 {
                findings.append(HealthFinding(.warning, "Low spare capacity", "Available spare is \(n.availableSparePercent)%."))
            }
            if n.percentageUsed >= 100 {
                findings.append(HealthFinding(.error, "Rated endurance exceeded",
                                              "The drive reports \(n.percentageUsed)% of its rated write endurance used."))
            } else if n.percentageUsed >= 80 {
                findings.append(HealthFinding(.warning, "High wear", "The drive reports \(n.percentageUsed)% of its rated write endurance used."))
            } else {
                findings.append(HealthFinding(.info, "Wear level", "\(n.percentageUsed)% of rated endurance used, \(n.availableSparePercent)% spare available."))
            }
            if n.mediaErrors > 0 {
                findings.append(HealthFinding(.error, "Media errors recorded",
                                              "The controller has recorded \(n.mediaErrors) unrecovered data integrity errors."))
            }
            if n.criticalTemperatureMinutes > 0 {
                findings.append(HealthFinding(.warning, "Critical temperature history",
                                              "The drive has spent \(n.criticalTemperatureMinutes) minutes above its critical temperature."))
            }
            if n.unsafeShutdowns > 1000 {
                findings.append(HealthFinding(.info, "Many unsafe shutdowns", "\(n.unsafeShutdowns) unsafe shutdowns recorded."))
            }
        }

        for a in report.ataAttributes {
            if a.isFailingNow {
                findings.append(HealthFinding(.fatal, "SMART attribute failing: \(a.name)",
                                              "Normalised value \(a.current) is at or below the failure threshold \(a.threshold ?? 0)."))
            } else if a.failedInPast {
                findings.append(HealthFinding(.warning, "SMART attribute failed in the past: \(a.name)",
                                              "Worst value \(a.worst) reached the failure threshold \(a.threshold ?? 0)."))
            }
            let raw = a.raw & 0xFFFF_FFFF
            switch a.id {
            case 5, 196:
                if raw > 0 {
                    findings.append(HealthFinding(raw > 100 ? .error : .warning, a.name,
                                                  "\(raw) sectors have been remapped to spares. A growing count indicates failing media."))
                }
            case 197:
                if raw > 0 {
                    findings.append(HealthFinding(.error, "Pending sectors", "\(raw) sectors are unstable and waiting to be remapped."))
                }
            case 198:
                if raw > 0 {
                    findings.append(HealthFinding(.error, "Offline uncorrectable sectors", "\(raw) sectors could not be read during offline scanning."))
                }
            case 187:
                if raw > 0 {
                    findings.append(HealthFinding(.warning, "Reported uncorrectable errors", "\(raw) errors could not be recovered using ECC."))
                }
            case 10:
                if raw > 0 { findings.append(HealthFinding(.warning, "Spin retries", "The motor needed \(raw) retries to spin up.")) }
            case 199:
                if raw > 0 {
                    findings.append(HealthFinding(.warning, "Interface CRC errors",
                                                  "\(raw) transfer errors between drive and host – usually a bad cable, port or enclosure."))
                }
            case 184:
                if raw > 0 { findings.append(HealthFinding(.error, "End-to-end errors", "\(raw) parity errors in the drive's internal data path.")) }
            default:
                break
            }
        }
        if report.ataThresholdExceeded == true && !findings.contains(where: { $0.severity == .fatal }) {
            findings.append(HealthFinding(.fatal, "SMART threshold exceeded", "SMART RETURN STATUS reports a threshold exceeded condition."))
        }

        if let t = report.temperatureCelsius {
            if t >= 70 {
                findings.append(HealthFinding(.warning, "High temperature", "Current temperature is \(t) °C."))
            } else {
                findings.append(HealthFinding(.info, "Temperature", "\(t) °C"))
            }
        }

        if let s = report.ioStatistics {
            if s.readErrors > 0 || s.writeErrors > 0 {
                findings.append(HealthFinding(.warning, "I/O errors since attach",
                                              "macOS has recorded \(s.readErrors) read errors and \(s.writeErrors) write errors on this drive since it was connected or since boot."))
            }
            if s.readRetries > 0 || s.writeRetries > 0 {
                findings.append(HealthFinding(.warning, "I/O retries since attach",
                                              "macOS has needed \(s.readRetries) read retries and \(s.writeRetries) write retries."))
            }
        }

        report.findings = findings
        let worst = findings.map(\.severity).max() ?? .info
        if worst >= .error {
            report.grade = .bad
        } else if worst == .warning {
            report.grade = .caution
        } else if report.smartStatus == .passing || report.nvme != nil || !report.ataAttributes.isEmpty || report.ioStatistics != nil {
            report.grade = .good
        } else {
            report.grade = .unknown
        }
    }

    /// Compares snapshots taken before and after (part of) a test and reports degradation.
    public static func degradation(from before: DiagnosticsReport, to after: DiagnosticsReport) -> [HealthFinding] {
        var r: [HealthFinding] = []
        if before.smartStatus != .failing && after.smartStatus == .failing {
            r.append(HealthFinding(.fatal, "SMART status changed to FAILING during the test"))
        }
        if let b = before.nvme, let a = after.nvme {
            if a.mediaErrors > b.mediaErrors {
                r.append(HealthFinding(.error, "NVMe media errors increased", "\(b.mediaErrors) → \(a.mediaErrors) during the test."))
            }
            if a.errorLogEntries > b.errorLogEntries {
                r.append(HealthFinding(.warning, "NVMe error log entries increased", "\(b.errorLogEntries) → \(a.errorLogEntries)."))
            }
            if a.criticalWarning != 0 && a.criticalWarning != b.criticalWarning {
                r.append(HealthFinding(.error, "NVMe critical warning raised", a.criticalWarningDescriptions.joined(separator: "; ")))
            }
            if a.availableSparePercent < b.availableSparePercent {
                r.append(HealthFinding(.warning, "NVMe spare capacity dropped", "\(b.availableSparePercent)% → \(a.availableSparePercent)%."))
            }
        }
        for id in ATASMARTParser.criticalIDs.union([199]) {
            guard let b = before.attribute(id), let a = after.attribute(id) else { continue }
            let braw = b.raw & 0xFFFF_FFFF, araw = a.raw & 0xFFFF_FFFF
            if araw > braw {
                let sev: IssueSeverity = id == 199 || id == 188 ? .warning : .error
                r.append(HealthFinding(sev, "\(a.name) increased", "\(braw) → \(araw) during the test."))
            }
            if a.isFailingNow && !b.isFailingNow {
                r.append(HealthFinding(.fatal, "\(a.name) dropped below its failure threshold"))
            }
        }
        if let b = before.ioStatistics, let a = after.ioStatistics {
            // Counters reset when a drive is re-attached; only compare monotonic growth.
            if a.readErrors > b.readErrors {
                r.append(HealthFinding(.error, "Read errors reported by macOS", "\(a.readErrors - b.readErrors) new read errors during the test."))
            }
            if a.writeErrors > b.writeErrors {
                r.append(HealthFinding(.error, "Write errors reported by macOS", "\(a.writeErrors - b.writeErrors) new write errors during the test."))
            }
            if a.readRetries > b.readRetries {
                r.append(HealthFinding(.warning, "Read retries reported by macOS", "\(a.readRetries - b.readRetries) new read retries during the test."))
            }
            if a.writeRetries > b.writeRetries {
                r.append(HealthFinding(.warning, "Write retries reported by macOS", "\(a.writeRetries - b.writeRetries) new write retries during the test."))
            }
        }
        if let bt = before.temperatureCelsius, let at = after.temperatureCelsius, at >= 70, at > bt {
            r.append(HealthFinding(.warning, "Drive became hot during the test", "\(bt) °C → \(at) °C."))
        }
        return r
    }
}

/// Parses `smartctl --json -a` output (smartmontools 7+).
public enum SmartctlParser {
    public static func apply(json data: Data, to report: inout DiagnosticsReport) -> Bool {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        var any = false
        func num(_ v: Any?) -> UInt64? {
            if let n = v as? NSNumber { return n.int64Value < 0 ? 0 : n.uint64Value }
            return nil
        }
        if let ss = root["smart_status"] as? [String: Any], let passed = ss["passed"] as? Bool {
            report.smartStatus = passed ? .passing : .failing
            any = true
        }
        if let t = root["temperature"] as? [String: Any], let c = num(t["current"]) {
            report.temperatureCelsius = Int(c)
            any = true
        }
        if let p = root["power_on_time"] as? [String: Any], let h = num(p["hours"]) { report.powerOnHours = h }
        if let pc = num(root["power_cycle_count"]) { report.powerCycles = pc }

        if let table = (root["ata_smart_attributes"] as? [String: Any])?["table"] as? [[String: Any]] {
            report.ataAttributes = table.compactMap { e in
                guard let id = num(e["id"]) else { return nil }
                let rawDict = e["raw"] as? [String: Any]
                let flags = (e["flags"] as? [String: Any]).flatMap { num($0["value"]) } ?? 0
                let thresh = num(e["thresh"]).map { Int($0) }
                return ATASMARTAttribute(id: Int(id), name: (e["name"] as? String)?.replacingOccurrences(of: "_", with: " ") ?? ATASMARTParser.name(for: Int(id)),
                                         flags: UInt16(truncatingIfNeeded: flags), current: Int(num(e["value"]) ?? 0),
                                         worst: Int(num(e["worst"]) ?? 0), threshold: thresh,
                                         raw: num(rawDict?["value"]) ?? 0, rawString: rawDict?["string"] as? String)
            }
            any = any || !report.ataAttributes.isEmpty
        }

        if let n = root["nvme_smart_health_information_log"] as? [String: Any] {
            let sensors = (n["temperature_sensors"] as? [NSNumber])?.map { $0.intValue + 273 } ?? []
            report.nvme = NVMeHealthLog(
                criticalWarning: UInt8(truncatingIfNeeded: num(n["critical_warning"]) ?? 0),
                temperatureKelvin: Int(num(n["temperature"]) ?? 0) + 273,
                availableSparePercent: Int(num(n["available_spare"]) ?? 0),
                availableSpareThresholdPercent: Int(num(n["available_spare_threshold"]) ?? 0),
                percentageUsed: Int(num(n["percentage_used"]) ?? 0),
                dataUnitsRead: num(n["data_units_read"]) ?? 0,
                dataUnitsWritten: num(n["data_units_written"]) ?? 0,
                hostReadCommands: num(n["host_reads"]) ?? 0,
                hostWriteCommands: num(n["host_writes"]) ?? 0,
                controllerBusyMinutes: num(n["controller_busy_time"]) ?? 0,
                powerCycles: num(n["power_cycles"]) ?? 0,
                powerOnHours: num(n["power_on_hours"]) ?? 0,
                unsafeShutdowns: num(n["unsafe_shutdowns"]) ?? 0,
                mediaErrors: num(n["media_errors"]) ?? 0,
                errorLogEntries: num(n["num_err_log_entries"]) ?? 0,
                warningTemperatureMinutes: UInt32(truncatingIfNeeded: num(n["warning_temp_time"]) ?? 0),
                criticalTemperatureMinutes: UInt32(truncatingIfNeeded: num(n["critical_comp_time"]) ?? 0),
                temperatureSensorsKelvin: sensors)
            any = true
        }

        var props: [KeyValue] = []
        if let m = root["model_name"] as? String { props.append(KeyValue("Model", m)) }
        if let s = root["serial_number"] as? String { props.append(KeyValue("Serial Number", s)) }
        if let f = root["firmware_version"] as? String { props.append(KeyValue("Firmware", f)) }
        if let r = root["rotation_rate"] as? NSNumber {
            props.append(KeyValue("Rotation Rate", r.intValue == 0 ? "Solid State" : "\(r.intValue) rpm"))
        }
        if let ver = (root["ata_version"] as? [String: Any])?["string"] as? String { props.append(KeyValue("ATA Version", ver)) }
        if let sata = (root["interface_speed"] as? [String: Any])?["current"] as? [String: Any], let s = sata["string"] as? String {
            props.append(KeyValue("Interface Speed", s))
        }
        for kv in props where !report.properties.contains(where: { $0.key == kv.key }) { report.properties.append(kv) }
        return any
    }
}
