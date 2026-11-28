import CDriveKit
import Foundation

/// Collects everything the system can tell us about a drive's health.
///
/// Sources, in order of preference:
/// 1. Native SMART through Apple's IOKit user clients (NVMe and SATA).
/// 2. `smartctl` from smartmontools, if installed (e.g. via Homebrew).
///    It can reach some USB enclosures that support SAT pass-through.
/// 3. `diskutil info` SMART status.
/// 4. IOBlockStorageDriver error/retry counters (every local drive, incl. USB).
/// 5. For network shares: protocol details (`smbutil statshares`, `nfsstat -m`) and a latency probe.
public struct SystemDiagnosticsProvider: DiagnosticsProviding {
    public init() {}

    public static let smartctlSearchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/local/sbin", "/opt/local/sbin", "/usr/sbin", "/usr/bin"]

    public func collect(for drive: Drive) -> DiagnosticsReport {
        var report = DiagnosticsReport(driveID: drive.id)
        if drive.kind == .network {
            collectNetwork(drive, into: &report)
        } else if let bsd = drive.bsdName {
            collectLocal(drive, bsd: bsd, into: &report)
        }
        HealthAssessment.evaluate(&report)
        return report
    }

    // MARK: Local drives

    private func collectLocal(_ drive: Drive, bsd: String, into report: inout DiagnosticsReport) {
        var props: [KeyValue] = []
        if let m = drive.model { props.append(KeyValue("Model", m)) }
        if let v = drive.vendor { props.append(KeyValue("Vendor", v)) }
        if let s = drive.serialNumber { props.append(KeyValue("Serial Number", s)) }
        if let f = drive.firmwareRevision { props.append(KeyValue("Firmware", f)) }
        props.append(KeyValue("Capacity", "\(ByteFormat.decimal(drive.capacityBytes)) (\(drive.capacityBytes) bytes)"))
        props.append(KeyValue("Connection", drive.bus.rawValue))
        props.append(KeyValue("Block Size", "\(drive.blockSize) bytes"))
        if let ss = drive.isSolidState { props.append(KeyValue("Media", ss ? "Solid State" : "Rotational")) }
        report.properties = props

        var gotSMART = false
        var kind: Int32 = 0
        if dt_smart_capability(bsd, &kind) != 0 {
            if kind == 2 { gotSMART = readNVMe(bsd, into: &report) }
            if kind == 1 { gotSMART = readATA(bsd, into: &report) }
        }
        if !gotSMART, let smartctl = Shell.firstExecutable(named: "smartctl", in: Self.smartctlSearchPaths) {
            gotSMART = readSmartctl(smartctl, bsd: bsd, usb: drive.bus == .usb, into: &report)
        } else if !gotSMART && drive.bus == .usb {
            report.notes.append("Install smartmontools (brew install smartmontools) to try reading SMART data through USB enclosures that support SAT pass-through.")
        }

        #if os(macOS)
        if let info = DiskUtil.info(bsd) {
            if let status = info["SMARTStatus"] as? String {
                report.properties.append(KeyValue("diskutil SMART Status", status))
                if report.smartStatus == .unknown || report.smartStatus == .notSupported {
                    switch status.lowercased() {
                    case "verified": report.smartStatus = .passing
                    case "failing": report.smartStatus = .failing
                    case "not supported": report.smartStatus = .notSupported
                    default: break
                    }
                }
            }
            if let tree = info["DeviceTreePath"] as? String { report.properties.append(KeyValue("Device Tree", tree)) }
            if let removable = info["RemovableMediaOrExternalDevice"] as? Bool {
                report.properties.append(KeyValue("Removable / External", removable ? "Yes" : "No"))
            }
        }
        report.ioStatistics = IORegistry.statistics(bsd: bsd)
        #endif
        if !gotSMART && report.smartStatus == .unknown { report.smartStatus = .notSupported }
        for (k, v) in drive.properties.sorted(by: { $0.key < $1.key }) where !report.properties.contains(where: { $0.key == k }) {
            report.properties.append(KeyValue(k, v))
        }
    }

    private func readNVMe(_ bsd: String, into report: inout DiagnosticsReport) -> Bool {
        var log = [UInt8](repeating: 0, count: 512)
        var err = [CChar](repeating: 0, count: 256)
        guard dt_nvme_smart_read(bsd, &log, &err, 256) == 0, let parsed = NVMeHealthLog.parse(log) else {
            report.notes.append("NVMe SMART: " + String(cString: err))
            return false
        }
        report.nvme = parsed
        report.smartSource = "IOKit NVMe SMART"
        report.smartStatus = parsed.criticalWarning == 0 ? .passing : .failing
        report.temperatureCelsius = parsed.temperatureKelvin > 0 ? parsed.temperatureCelsius : nil
        report.powerOnHours = parsed.powerOnHours
        report.powerCycles = parsed.powerCycles
        var identify = [UInt8](repeating: 0, count: 4096)
        if dt_nvme_identify(bsd, &identify, &err, 256) == 0, let id = NVMeIdentity.parse(identify) {
            report.nvmeIdentity = id
            report.properties.append(KeyValue("NVMe Model", id.modelNumber))
            report.properties.append(KeyValue("NVMe Firmware", id.firmwareRevision))
        }
        return true
    }

    private func readATA(_ bsd: String, into report: inout DiagnosticsReport) -> Bool {
        var data = [UInt8](repeating: 0, count: 512)
        var thresholds = [UInt8](repeating: 0, count: 512)
        var exceeded: Int32 = 0
        var err = [CChar](repeating: 0, count: 256)
        guard dt_ata_smart_read(bsd, &data, &thresholds, &exceeded, &err, 256) == 0 else {
            report.notes.append("ATA SMART: " + String(cString: err))
            return false
        }
        report.ataAttributes = ATASMARTParser.parse(data: data, thresholds: thresholds)
        report.ataThresholdExceeded = exceeded != 0
        report.smartSource = "IOKit ATA SMART"
        report.smartStatus = exceeded != 0 || report.ataAttributes.contains(where: \.isFailingNow) ? .failing : .passing
        if let t = report.attribute(194) ?? report.attribute(190) { report.temperatureCelsius = Int(t.raw & 0xFF) }
        if let p = report.attribute(9) { report.powerOnHours = p.raw & 0xFFFF_FFFF }
        if let c = report.attribute(12) { report.powerCycles = c.raw & 0xFFFF_FFFF }
        return !report.ataAttributes.isEmpty || exceeded != 0
    }

    private func readSmartctl(_ path: String, bsd: String, usb: Bool, into report: inout DiagnosticsReport) -> Bool {
        var attempts: [[String]] = [["-a", "-j", "/dev/\(bsd)"]]
        if usb { attempts.append(["-a", "-j", "-d", "sat", "/dev/\(bsd)"]) }
        for args in attempts {
            guard let r = try? Shell.run(path, args, timeout: 60), !r.stdout.isEmpty else { continue }
            if SmartctlParser.apply(json: r.stdout, to: &report) {
                report.smartSource = "smartctl" + (args.contains("sat") ? " (SAT)" : "")
                return true
            }
        }
        report.notes.append("smartctl could not read SMART data from this device.")
        return false
    }

    // MARK: Network shares

    private func collectNetwork(_ drive: Drive, into report: inout DiagnosticsReport) {
        let proto = drive.properties["Protocol"] ?? "Network"
        var info = NetworkShareInfo(protocolName: proto, server: drive.properties["Server"] ?? "",
                                    share: drive.properties["Share"] ?? "")
        report.smartStatus = .notSupported
        report.properties = [
            KeyValue("Protocol", proto),
            KeyValue("Server", info.server),
            KeyValue("Share", info.share),
            KeyValue("Mounted From", drive.properties["Mounted From"] ?? ""),
            KeyValue("Capacity", ByteFormat.decimal(drive.capacityBytes)),
        ]
        guard let volume = drive.volumes.first else { return }
        report.properties.append(KeyValue("Mount Point", volume.mountPoint))
        report.properties.append(KeyValue("Free Space", ByteFormat.decimal(volume.availableBytes)))
        report.properties.append(KeyValue("Writable", volume.isWritable ? "Yes" : "No"))

        #if os(macOS)
        if proto == "SMB", let r = try? Shell.run("/usr/bin/smbutil", ["statshares", "-m", volume.mountPoint], timeout: 15), r.status == 0 {
            info.attributes = Self.parseStatShares(r.output)
        }
        if proto == "NFS", let r = try? Shell.run("/usr/bin/nfsstat", ["-m", volume.mountPoint], timeout: 15), r.status == 0 {
            let opts = r.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if opts.count > 1 { info.attributes = opts.dropFirst().map { KeyValue("NFS", $0) } }
        }
        #endif

        // Latency probe: metadata round-trips to the server.
        var hist = LatencyHistogram()
        for i in 0..<20 {
            var st = stat()
            let t0 = MonotonicClock.now()
            let path = i % 2 == 0 ? volume.mountPoint : (volume.mountPoint as NSString).appendingPathComponent(".")
            if stat(path, &st) == 0 { hist.record(MonotonicClock.now() &- t0) }
            _ = try? FileManager.default.contentsOfDirectory(atPath: volume.mountPoint)
        }
        if hist.count > 0 {
            info.probeLatency = hist.summary(slowThresholdNanos: 500_000_000)
            report.properties.append(KeyValue("Metadata latency (median)", ByteFormat.latency(hist.percentile(50))))
            if hist.percentile(50) > 200_000_000 {
                report.findings.append(HealthFinding(.warning, "High network latency", "Median metadata round-trip is \(ByteFormat.latency(hist.percentile(50)))."))
            }
        }
        report.network = info
        report.notes.append("Network shares do not expose SMART data; the file-level tests verify the whole path: server disks, network and protocol.")
    }

    static func parseStatShares(_ output: String) -> [KeyValue] {
        var kv: [KeyValue] = []
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("="), !trimmed.hasPrefix("-") else { continue }
            let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let key = String(parts[0])
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if key == "SHARE" || key.hasPrefix("ATTRIBUTE") { continue }
            let pretty = key.replacingOccurrences(of: "_", with: " ").capitalized
            if !kv.contains(where: { $0.key == pretty }) { kv.append(KeyValue(pretty, value)) }
        }
        return kv
    }
}
