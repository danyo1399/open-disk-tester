import Foundation

public enum SMARTOverallStatus: String, Codable, Sendable {
    case passing = "Passing"
    case failing = "Failing"
    case notSupported = "Not supported"
    case unknown = "Unknown"
}

public struct KeyValue: Codable, Sendable, Hashable, Identifiable {
    public var id: String { key }
    public var key: String
    public var value: String
    public init(_ key: String, _ value: String) {
        self.key = key
        self.value = value
    }
}

public struct ATASMARTAttribute: Codable, Sendable, Identifiable, Equatable {
    public var id: Int
    public var name: String
    public var flags: UInt16
    public var current: Int
    public var worst: Int
    public var threshold: Int?
    public var raw: UInt64
    public var rawString: String?

    public var isPrefailure: Bool { flags & 0x1 != 0 }
    public var isFailingNow: Bool {
        guard let t = threshold, t > 0, t < 0xFE else { return false }
        return current <= t
    }
    public var failedInPast: Bool {
        guard let t = threshold, t > 0, t < 0xFE else { return false }
        return worst <= t
    }

    /// Raw value interpreted the way most tools display it.
    public var displayRaw: String {
        if let s = rawString { return s }
        if id == 190 || id == 194 { return "\(raw & 0xFF) °C" }
        if id == 9 { return "\(raw & 0xFFFF_FFFF) h" }
        return "\(raw)"
    }

    public init(id: Int, name: String, flags: UInt16, current: Int, worst: Int, threshold: Int?, raw: UInt64, rawString: String? = nil) {
        self.id = id
        self.name = name
        self.flags = flags
        self.current = current
        self.worst = worst
        self.threshold = threshold
        self.raw = raw
        self.rawString = rawString
    }
}

/// NVMe SMART / Health Information (log page 02h).
public struct NVMeHealthLog: Codable, Sendable, Equatable {
    public var criticalWarning: UInt8
    public var temperatureKelvin: Int
    public var availableSparePercent: Int
    public var availableSpareThresholdPercent: Int
    public var percentageUsed: Int
    public var dataUnitsRead: UInt64
    public var dataUnitsWritten: UInt64
    public var hostReadCommands: UInt64
    public var hostWriteCommands: UInt64
    public var controllerBusyMinutes: UInt64
    public var powerCycles: UInt64
    public var powerOnHours: UInt64
    public var unsafeShutdowns: UInt64
    public var mediaErrors: UInt64
    public var errorLogEntries: UInt64
    public var warningTemperatureMinutes: UInt32
    public var criticalTemperatureMinutes: UInt32
    public var temperatureSensorsKelvin: [Int]

    public var temperatureCelsius: Int { temperatureKelvin - 273 }
    /// Data units are 1000 × 512 bytes.
    public var bytesRead: Double { Double(dataUnitsRead) * 512_000 }
    public var bytesWritten: Double { Double(dataUnitsWritten) * 512_000 }

    public var criticalWarningDescriptions: [String] {
        var r: [String] = []
        if criticalWarning & 0x01 != 0 { r.append("available spare capacity is below threshold") }
        if criticalWarning & 0x02 != 0 { r.append("temperature is outside the safe range") }
        if criticalWarning & 0x04 != 0 { r.append("NVM subsystem reliability is degraded (media or internal errors)") }
        if criticalWarning & 0x08 != 0 { r.append("media has been placed in read-only mode") }
        if criticalWarning & 0x10 != 0 { r.append("volatile memory backup device has failed") }
        if criticalWarning & 0x20 != 0 { r.append("persistent memory region has become read-only") }
        return r
    }

    /// Parses the 512-byte log page.
    public static func parse(_ b: [UInt8]) -> NVMeHealthLog? {
        guard b.count >= 512 else { return nil }
        func u16(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
        func u32(_ o: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[o + $1]) << (8 * UInt32($1)) } }
        /// 128-bit little-endian counter, saturated to 64 bits.
        func u128(_ o: Int) -> UInt64 {
            let hi = (8..<16).contains { b[o + $0] != 0 }
            if hi { return .max }
            return (0..<8).reduce(UInt64(0)) { $0 | UInt64(b[o + $1]) << (8 * UInt64($1)) }
        }
        var sensors: [Int] = []
        for i in 0..<8 {
            let v = u16(200 + i * 2)
            if v != 0 { sensors.append(v) }
        }
        return NVMeHealthLog(criticalWarning: b[0], temperatureKelvin: u16(1), availableSparePercent: Int(b[3]),
                             availableSpareThresholdPercent: Int(b[4]), percentageUsed: Int(b[5]),
                             dataUnitsRead: u128(32), dataUnitsWritten: u128(48), hostReadCommands: u128(64),
                             hostWriteCommands: u128(80), controllerBusyMinutes: u128(96), powerCycles: u128(112),
                             powerOnHours: u128(128), unsafeShutdowns: u128(144), mediaErrors: u128(160),
                             errorLogEntries: u128(176), warningTemperatureMinutes: u32(192),
                             criticalTemperatureMinutes: u32(196), temperatureSensorsKelvin: sensors)
    }
}

public struct NVMeIdentity: Codable, Sendable, Equatable {
    public var serialNumber: String
    public var modelNumber: String
    public var firmwareRevision: String

    public static func parse(_ b: [UInt8]) -> NVMeIdentity? {
        guard b.count >= 72 else { return nil }
        func str(_ r: Range<Int>) -> String {
            String(decoding: b[r].filter { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        let id = NVMeIdentity(serialNumber: str(4..<24), modelNumber: str(24..<64), firmwareRevision: str(64..<72))
        return id.modelNumber.isEmpty && id.serialNumber.isEmpty ? nil : id
    }
}

public enum ATASMARTParser {
    public static func parse(data: [UInt8], thresholds: [UInt8]) -> [ATASMARTAttribute] {
        guard data.count >= 362 else { return [] }
        var thresholdByID: [Int: Int] = [:]
        if thresholds.count >= 362 {
            for i in 0..<30 {
                let o = 2 + i * 12
                let id = Int(thresholds[o])
                if id != 0 { thresholdByID[id] = Int(thresholds[o + 1]) }
            }
        }
        var attrs: [ATASMARTAttribute] = []
        for i in 0..<30 {
            let o = 2 + i * 12
            let id = Int(data[o])
            guard id != 0 else { continue }
            let flags = UInt16(data[o + 1]) | UInt16(data[o + 2]) << 8
            var raw: UInt64 = 0
            for k in 0..<6 { raw |= UInt64(data[o + 5 + k]) << (8 * UInt64(k)) }
            attrs.append(ATASMARTAttribute(id: id, name: ATASMARTParser.name(for: id), flags: flags,
                                           current: Int(data[o + 3]), worst: Int(data[o + 4]),
                                           threshold: thresholdByID[id], raw: raw))
        }
        return attrs
    }

    public static func name(for id: Int) -> String {
        names[id] ?? "Vendor Specific \(id)"
    }

    /// Attributes whose raw value going above zero (or increasing) indicates
    /// media degradation.
    public static let criticalIDs: Set<Int> = [5, 10, 184, 187, 188, 196, 197, 198, 201]

    static let names: [Int: String] = [
        1: "Raw Read Error Rate", 2: "Throughput Performance", 3: "Spin-Up Time", 4: "Start/Stop Count",
        5: "Reallocated Sectors Count", 7: "Seek Error Rate", 8: "Seek Time Performance", 9: "Power-On Hours",
        10: "Spin Retry Count", 11: "Calibration Retry Count", 12: "Power Cycle Count", 13: "Soft Read Error Rate",
        22: "Current Helium Level", 160: "Uncorrectable Sector Count", 161: "Valid Spare Blocks",
        163: "Initial Invalid Blocks", 164: "Total Erase Count", 165: "Maximum Erase Count", 166: "Minimum Erase Count",
        167: "Average Erase Count", 168: "Max NAND Erase Count", 169: "Remaining Life",
        170: "Available Reserved Space", 171: "Program Fail Count", 172: "Erase Fail Count",
        173: "Wear Leveling Count", 174: "Unexpected Power Loss Count", 175: "Power Loss Protection Failure",
        176: "Erase Fail Count (Chip)", 177: "Wear Range Delta", 178: "Used Reserved Block Count (Chip)",
        179: "Used Reserved Block Count", 180: "Unused Reserved Block Count", 181: "Program Fail Count Total",
        182: "Erase Fail Count Total", 183: "Runtime Bad Block / SATA Downshift", 184: "End-to-End Error",
        187: "Reported Uncorrectable Errors", 188: "Command Timeout", 189: "High Fly Writes",
        190: "Airflow Temperature", 191: "G-Sense Error Rate", 192: "Power-off Retract Count",
        193: "Load Cycle Count", 194: "Temperature", 195: "Hardware ECC Recovered", 196: "Reallocation Event Count",
        197: "Current Pending Sector Count", 198: "Offline Uncorrectable Sector Count", 199: "UDMA CRC Error Count",
        200: "Multi-Zone Error Rate", 201: "Soft Read Error Rate", 202: "Data Address Mark Errors",
        206: "Flying Height", 210: "Vibration During Write", 220: "Disk Shift", 222: "Loaded Hours",
        223: "Load/Unload Retry Count", 224: "Load Friction", 225: "Load/Unload Cycle Count", 226: "Load-in Time",
        230: "Drive Life Protection Status", 231: "SSD Life Left / Temperature", 232: "Endurance Remaining",
        233: "Media Wearout Indicator", 234: "Average Erase Count / Total NAND Writes", 235: "Good Block Count",
        240: "Head Flying Hours", 241: "Total LBAs Written", 242: "Total LBAs Read", 243: "Total LBAs Written (Expanded)",
        244: "Total LBAs Read (Expanded)", 249: "NAND Writes (1 GiB)", 250: "Read Error Retry Rate",
        251: "Minimum Spares Remaining", 252: "Newly Added Bad Flash Block", 254: "Free Fall Protection",
    ]
}

/// Error counters maintained by the macOS block storage driver
/// (IOBlockStorageDriver "Statistics"). Available for every local drive,
/// including USB drives that do not expose SMART.
public struct IOStatistics: Codable, Sendable, Equatable {
    public var bytesRead: UInt64 = 0
    public var bytesWritten: UInt64 = 0
    public var readOperations: UInt64 = 0
    public var writeOperations: UInt64 = 0
    public var readErrors: UInt64 = 0
    public var writeErrors: UInt64 = 0
    public var readRetries: UInt64 = 0
    public var writeRetries: UInt64 = 0
    public var totalReadTimeNanos: UInt64 = 0
    public var totalWriteTimeNanos: UInt64 = 0
    public var latentReadTimeNanos: UInt64 = 0
    public var latentWriteTimeNanos: UInt64 = 0

    public init() {}

    public static func fromIOKit(_ dict: [String: Any]) -> IOStatistics {
        func v(_ k: String) -> UInt64 {
            if let n = dict[k] as? NSNumber { return n.uint64Value }
            if let n = dict[k] as? UInt64 { return n }
            if let n = dict[k] as? Int { return UInt64(max(n, 0)) }
            return 0
        }
        var s = IOStatistics()
        s.bytesRead = v("Bytes (Read)")
        s.bytesWritten = v("Bytes (Write)")
        s.readOperations = v("Operations (Read)")
        s.writeOperations = v("Operations (Write)")
        s.readErrors = v("Errors (Read)")
        s.writeErrors = v("Errors (Write)")
        s.readRetries = v("Retries (Read)")
        s.writeRetries = v("Retries (Write)")
        s.totalReadTimeNanos = v("Total Time (Read)")
        s.totalWriteTimeNanos = v("Total Time (Write)")
        s.latentReadTimeNanos = v("Latency Time (Read)")
        s.latentWriteTimeNanos = v("Latency Time (Write)")
        return s
    }

    public var averageReadLatencyNanos: UInt64? { readOperations > 0 ? totalReadTimeNanos / readOperations : nil }
    public var averageWriteLatencyNanos: UInt64? { writeOperations > 0 ? totalWriteTimeNanos / writeOperations : nil }
}

public struct NetworkShareInfo: Codable, Sendable, Equatable {
    public var protocolName: String
    public var server: String
    public var share: String
    public var attributes: [KeyValue] = []
    public var probeLatency: LatencySummary?

    public init(protocolName: String, server: String, share: String) {
        self.protocolName = protocolName
        self.server = server
        self.share = share
    }
}

public struct HealthFinding: Codable, Sendable, Equatable, Identifiable {
    public var id: String { title + detail }
    public var severity: IssueSeverity
    public var title: String
    public var detail: String

    public init(_ severity: IssueSeverity, _ title: String, _ detail: String = "") {
        self.severity = severity
        self.title = title
        self.detail = detail
    }
}

public enum HealthGrade: String, Codable, Sendable {
    case good = "Good"
    case caution = "Caution"
    case bad = "Bad"
    case unknown = "Unknown"
}

public struct DiagnosticsReport: Codable, Sendable {
    public var driveID: String
    public var collectedAt = Date()
    public var smartStatus: SMARTOverallStatus = .unknown
    public var smartSource: String?
    public var nvme: NVMeHealthLog?
    public var nvmeIdentity: NVMeIdentity?
    public var ataAttributes: [ATASMARTAttribute] = []
    public var ataThresholdExceeded: Bool?
    public var temperatureCelsius: Int?
    public var powerOnHours: UInt64?
    public var powerCycles: UInt64?
    public var ioStatistics: IOStatistics?
    public var network: NetworkShareInfo?
    public var properties: [KeyValue] = []
    public var notes: [String] = []
    public var findings: [HealthFinding] = []
    public var grade: HealthGrade = .unknown

    public init(driveID: String) { self.driveID = driveID }

    public func attribute(_ id: Int) -> ATASMARTAttribute? { ataAttributes.first { $0.id == id } }
}

/// Source of diagnostics snapshots, injected into the test runner.
public protocol DiagnosticsProviding: Sendable {
    func collect(for drive: Drive) -> DiagnosticsReport
}
