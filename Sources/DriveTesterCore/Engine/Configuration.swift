import Foundation

/// The individual tests that make up a test plan.
public enum StageKind: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Fill free space with address-stamped data, flush, read everything back and verify.
    case fillVerify
    /// Multi-threaded random 4 KiB reads/writes with continuous verification and lost-write detection.
    case randomIO
    /// Create / write / rename / stat / read / delete thousands of small files.
    case metadataStress
    /// Write + full flush (F_FULLFSYNC) latency and durability check.
    case flushLatency
    /// Read every sector of the raw device; locate unreadable and slow regions. Requires administrator rights.
    case surfaceRead
    /// DESTRUCTIVE: write test patterns to every sector of the raw device and verify them.
    case surfaceWrite

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fillVerify: return "Capacity & Data Integrity (fill + verify)"
        case .randomIO: return "Random I/O Stress & Verify"
        case .metadataStress: return "File System Metadata Stress"
        case .flushLatency: return "Flush / Sync Durability"
        case .surfaceRead: return "Full Surface Read Scan"
        case .surfaceWrite: return "Destructive Surface Write Test"
        }
    }

    public var shortName: String {
        switch self {
        case .fillVerify: return "Fill & Verify"
        case .randomIO: return "Random I/O"
        case .metadataStress: return "Metadata"
        case .flushLatency: return "Flush"
        case .surfaceRead: return "Surface Read"
        case .surfaceWrite: return "Surface Write"
        }
    }

    public var summary: String {
        switch self {
        case .fillVerify:
            return "Fills free space with address-stamped data, flushes it, then reads every byte back. Detects corruption, fake capacity, address aliasing and lost writes, and measures sequential throughput across the drive."
        case .randomIO:
            return "Several threads issue random reads and writes, verifying every read against the last write to that block. Measures IOPS and latency percentiles and finds stalls."
        case .metadataStress:
            return "Creates, renames, reads and deletes thousands of small files in a directory tree. Exercises the file system and is especially useful for network shares."
        case .flushLatency:
            return "Repeatedly writes and fully flushes data to stable storage, measuring flush latency and verifying the data afterwards."
        case .surfaceRead:
            return "Reads every block of the raw device to find unreadable sectors and slow regions, and draws a surface map. Non-destructive, needs administrator rights."
        case .surfaceWrite:
            return "Overwrites every block of the whole device with test patterns and verifies them. ERASES ALL DATA on the drive. Needs administrator rights."
        }
    }

    public var requiresVolume: Bool {
        switch self {
        case .fillVerify, .randomIO, .metadataStress, .flushLatency: return true
        case .surfaceRead, .surfaceWrite: return false
        }
    }

    public var requiresRawDevice: Bool { !requiresVolume }
    public var isDestructive: Bool { self == .surfaceWrite }
}

public enum LoopMode: Codable, Equatable, Sendable {
    case once
    case passes(Int)
    case duration(TimeInterval)
    /// Keep repeating the whole plan until a pass fails or the user stops the test.
    case untilFailureOrStopped

    public var description: String {
        switch self {
        case .once: return "Single pass"
        case .passes(let n): return "\(n) passes"
        case .duration(let s): return "Repeat for \(ByteFormat.duration(s))"
        case .untilFailureOrStopped: return "Repeat until failure or stopped"
        }
    }
}

public struct FillOptions: Codable, Equatable, Sendable {
    /// Fraction of available space to fill (0...1).
    public var fraction: Double = 0.9
    /// Upper bound in bytes (nil = no limit).
    public var maxBytes: UInt64?
    /// Space always left free on the volume.
    public var reserveBytes: UInt64 = 512 << 20
    public var chunkBytes: Int = 4 << 20
    public var fileBytes: UInt64 = 1 << 30
    public var keepFiles: Bool = false
    public init() {}
}

public struct RandomIOOptions: Codable, Equatable, Sendable {
    public var fileBytes: UInt64 = 1 << 30
    public var durationSeconds: Double = 60
    public var threads: Int = 4
    public var blockBytes: Int = 4096
    public var readPercent: Int = 70
    /// Optional cap on total operations (used by tests).
    public var maxOperations: Int?
    public init() {}
}

public struct MetadataOptions: Codable, Equatable, Sendable {
    public var directories: Int = 20
    public var filesPerDirectory: Int = 100
    public var maxFileBytes: Int = 64 << 10
    public var syncEvery: Int = 25
    public init() {}
}

public struct FlushOptions: Codable, Equatable, Sendable {
    public var iterations: Int = 200
    public var blockBytes: Int = 4096
    public init() {}
}

public struct SurfaceOptions: Codable, Equatable, Sendable {
    public var chunkBytes: Int = 1 << 20
    public var startOffset: UInt64 = 0
    /// Bytes to scan (nil = to the end of the device).
    public var length: UInt64?
    public var retries: Int = 2
    public var mapSegments: Int = 1000
    public var maxBadSectors: Int = 10_000
    public var writePatterns: [SurfacePattern] = [.stamped]
    public init() {}
}

public struct TestConfiguration: Codable, Equatable, Sendable {
    public var driveID: String
    public var driveName: String
    /// Directory on the target volume where file-level tests create scratch files.
    public var testDirectory: String?
    /// Raw device for surface tests, e.g. /dev/rdisk4.
    public var rawDevicePath: String?
    public var stages: [StageKind]
    public var loopMode: LoopMode = .once
    /// End the loop at the first failed pass (always true for `.untilFailureOrStopped`).
    public var stopOnFailure: Bool = true
    public var fill = FillOptions()
    public var randomIO = RandomIOOptions()
    public var metadata = MetadataOptions()
    public var flush = FlushOptions()
    public var surface = SurfaceOptions()
    /// A single I/O slower than this is reported as a warning.
    public var slowIOThresholdMs: Double = 1000
    /// A single I/O slower than this is reported as an error (likely a failing or retrying device).
    public var stallThresholdMs: Double = 10_000
    public var maxReportedIssues: Int = 250
    public var seed: UInt64 = UInt64.random(in: 1...UInt64.max)
    /// Must equal the BSD name of the drive for destructive stages to run.
    public var destructiveConfirmation: String?
    /// Collect SMART / IOKit diagnostics before and after every pass and flag degradation.
    public var monitorDiagnostics: Bool = true

    public init(driveID: String, driveName: String, testDirectory: String?, rawDevicePath: String?, stages: [StageKind]) {
        self.driveID = driveID
        self.driveName = driveName
        self.testDirectory = testDirectory
        self.rawDevicePath = rawDevicePath
        self.stages = stages
    }

    public var requiresRoot: Bool { stages.contains { $0.requiresRawDevice } }
    public var isDestructive: Bool { stages.contains { $0.isDestructive } }

    public var slowIONanos: UInt64 { UInt64(slowIOThresholdMs * 1_000_000) }
    public var stallNanos: UInt64 { UInt64(stallThresholdMs * 1_000_000) }

    /// Validates the configuration; returns human-readable problems.
    public func validationErrors() -> [String] {
        var errors: [String] = []
        if stages.isEmpty { errors.append("No tests selected.") }
        if stages.contains(where: { $0.requiresVolume }) && (testDirectory ?? "").isEmpty {
            errors.append("File-level tests need a writable volume or folder.")
        }
        if stages.contains(where: { $0.requiresRawDevice }) && (rawDevicePath ?? "").isEmpty {
            errors.append("Surface tests need a raw device.")
        }
        if isDestructive {
            let expected = rawDevicePath.map { ($0 as NSString).lastPathComponent.replacingOccurrences(of: "rdisk", with: "disk") }
            if destructiveConfirmation == nil || destructiveConfirmation != expected {
                errors.append("Destructive test not confirmed: type the device name (\(expected ?? "?")) to confirm erasing the drive.")
            }
        }
        if fill.fraction <= 0 || fill.fraction > 1 { errors.append("Fill fraction must be between 0 and 1.") }
        if fill.chunkBytes % PatternUnit.size != 0 { errors.append("Fill chunk size must be a multiple of 4 KiB.") }
        if randomIO.blockBytes % PatternUnit.size != 0 || randomIO.blockBytes <= 0 { errors.append("Random I/O block size must be a multiple of 4 KiB.") }
        if randomIO.threads < 1 || randomIO.threads > 64 { errors.append("Random I/O threads must be between 1 and 64.") }
        if surface.chunkBytes % PatternUnit.size != 0 { errors.append("Surface chunk size must be a multiple of 4 KiB.") }
        return errors
    }
}

/// Built-in test plans.
public enum TestProfile: String, Codable, CaseIterable, Sendable, Identifiable {
    case quick, standard, exhaustive, burnIn
    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .quick: return "Quick"
        case .standard: return "Standard"
        case .exhaustive: return "Exhaustive"
        case .burnIn: return "Burn-in (repeat until failure)"
        }
    }

    public var summary: String {
        switch self {
        case .quick: return "A few minutes. Verifies 2 GiB of data, short random I/O, metadata and flush checks."
        case .standard: return "Fills half the free space (up to 128 GiB) and runs every file-level test for longer."
        case .exhaustive: return "Fills all free space, long random I/O stress and, for local drives, a full surface read of every sector."
        case .burnIn: return "Exhaustive file-level tests repeated until a failure is found or you stop it."
        }
    }

    public func configuration(for drive: Drive, volume: Volume?, testDirectory: String? = nil) -> TestConfiguration {
        let dir = testDirectory ?? volume?.defaultTestDirectory
        var stages: [StageKind] = dir != nil ? [.fillVerify, .randomIO, .metadataStress, .flushLatency] : []
        if self == .exhaustive && drive.supportsSurfaceScan { stages.append(.surfaceRead) }
        if stages.isEmpty && drive.supportsSurfaceScan { stages = [.surfaceRead] }
        var c = TestConfiguration(driveID: drive.id, driveName: drive.name, testDirectory: dir,
                                  rawDevicePath: drive.rawDevicePath, stages: stages)
        let isNetwork = drive.kind == .network
        if let v = volume { c.fill.reserveBytes = v.recommendedReserveBytes }
        switch self {
        case .quick:
            c.fill.fraction = 1
            c.fill.maxBytes = 2 << 30
            c.fill.fileBytes = 512 << 20
            c.randomIO.fileBytes = 256 << 20
            c.randomIO.durationSeconds = 20
            c.metadata.directories = 10
            c.metadata.filesPerDirectory = 50
            c.flush.iterations = 50
        case .standard:
            c.fill.fraction = 0.5
            c.fill.maxBytes = 128 << 30
            c.randomIO.fileBytes = 1 << 30
            c.randomIO.durationSeconds = 60
            c.flush.iterations = 200
        case .exhaustive, .burnIn:
            c.fill.fraction = 1.0
            c.fill.maxBytes = nil
            c.randomIO.fileBytes = 4 << 30
            c.randomIO.durationSeconds = 300
            c.randomIO.threads = 8
            c.metadata.directories = 50
            c.metadata.filesPerDirectory = 200
            c.flush.iterations = 1000
            if self == .burnIn { c.loopMode = .untilFailureOrStopped }
        }
        if isNetwork {
            // Network shares have far higher per-operation latency.
            c.slowIOThresholdMs = 5000
            c.stallThresholdMs = 30_000
            c.fill.chunkBytes = 8 << 20
            c.randomIO.threads = min(c.randomIO.threads, 4)
        }
        return c
    }
}
