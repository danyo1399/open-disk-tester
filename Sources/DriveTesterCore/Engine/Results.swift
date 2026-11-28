import Foundation

public enum IssueSeverity: String, Codable, Sendable, Comparable {
    case info, warning, error, fatal

    private var rank: Int {
        switch self {
        case .info: return 0
        case .warning: return 1
        case .error: return 2
        case .fatal: return 3
        }
    }

    public static func < (a: IssueSeverity, b: IssueSeverity) -> Bool { a.rank < b.rank }
}

public enum IssueCategory: String, Codable, Sendable {
    case dataMismatch, readError, writeError, flushError, slowIO, stall, capacity, fileSystem, smart, ioStatistics, configuration, environment, other
}

public struct TestIssue: Codable, Sendable, Identifiable, Equatable {
    public var id = UUID()
    public var date = Date()
    public var pass: Int
    public var stage: StageKind?
    public var severity: IssueSeverity
    public var category: IssueCategory
    public var message: String
    public var offset: UInt64?
    public var path: String?

    public init(pass: Int, stage: StageKind?, severity: IssueSeverity, category: IssueCategory, message: String,
                offset: UInt64? = nil, path: String? = nil) {
        self.pass = pass
        self.stage = stage
        self.severity = severity
        self.category = category
        self.message = message
        self.offset = offset
        self.path = path
    }
}

public enum StageStatus: String, Codable, Sendable {
    case passed, warning, failed, skipped, cancelled

    public var symbol: String {
        switch self {
        case .passed: return "✔"
        case .warning: return "⚠"
        case .failed: return "✘"
        case .skipped: return "–"
        case .cancelled: return "■"
        }
    }
}

public struct Metric: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public var name: String
    public var value: String
    public var numeric: Double?

    public init(_ name: String, _ value: String, numeric: Double? = nil) {
        self.name = name
        self.value = value
        self.numeric = numeric
    }
}

public struct StageResult: Codable, Sendable, Identifiable {
    public var id: String { "\(pass)-\(stage.rawValue)" }
    public var stage: StageKind
    public var pass: Int
    public var status: StageStatus
    public var startedAt: Date
    public var durationSeconds: Double
    public var bytesWritten: UInt64 = 0
    public var bytesRead: UInt64 = 0
    public var bytesVerified: UInt64 = 0
    public var errorCount: Int = 0
    public var warningCount: Int = 0
    public var mismatchCounts: [String: Int] = [:]
    public var metrics: [Metric] = []
    public var readLatency: LatencySummary?
    public var writeLatency: LatencySummary?
    public var syncLatency: LatencySummary?
    public var throughput: [ThroughputSample] = []
    public var surfaceMap: [SurfaceSegment]?
    public var badSectors: [UInt64] = []
    public var notes: [String] = []

    public init(stage: StageKind, pass: Int, status: StageStatus, startedAt: Date, durationSeconds: Double) {
        self.stage = stage
        self.pass = pass
        self.status = status
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
    }
}

public struct PassResult: Codable, Sendable, Identifiable {
    public var id: Int { pass }
    public var pass: Int
    public var status: StageStatus
    public var startedAt: Date
    public var durationSeconds: Double
    public var stages: [StageResult]
    public var diagnosticsFindings: [String] = []
}

public enum Verdict: String, Codable, Sendable {
    case passed
    case passedWithWarnings
    case failed
    case cancelled
    case error

    public var title: String {
        switch self {
        case .passed: return "PASSED – drive is in good condition"
        case .passedWithWarnings: return "PASSED WITH WARNINGS"
        case .failed: return "FAILED – drive problems detected"
        case .cancelled: return "STOPPED – no complete pass"
        case .error: return "COULD NOT RUN"
        }
    }
}

public struct StageProgress: Codable, Sendable, Equatable {
    public var pass: Int
    public var stage: StageKind
    public var phase: String
    /// Progress of the current stage, 0...1.
    public var fraction: Double
    /// Progress of the whole pass, 0...1.
    public var passFraction: Double
    public var bytesDone: UInt64
    public var bytesTotal: UInt64
    public var bytesPerSecond: Double
    public var elapsedSeconds: Double
    public var etaSeconds: Double?
}

public struct LogEntry: Codable, Sendable, Identifiable, Equatable {
    public enum Level: String, Codable, Sendable { case debug, info, warning, error }
    public var id = UUID()
    public var date = Date()
    public var level: Level
    public var message: String

    public init(level: Level, message: String) {
        self.level = level
        self.message = message
    }
}

public struct RunReport: Codable, Sendable, Identifiable {
    public var id = UUID()
    public var appVersion: String = AppInfo.version
    public var hostName: String = ProcessInfo.processInfo.hostName
    public var osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString
    public var drive: Drive?
    public var configuration: TestConfiguration
    public var startedAt: Date
    public var endedAt: Date
    public var passesCompleted: Int
    public var passesFailed: Int
    public var stoppedByUser: Bool
    public var verdict: Verdict
    public var verdictReasons: [String]
    public var passes: [PassResult]
    public var issues: [TestIssue]
    public var totalIssueCounts: [String: Int]
    public var diagnosticsBefore: DiagnosticsReport?
    public var diagnosticsAfter: DiagnosticsReport?

    public var durationSeconds: Double { endedAt.timeIntervalSince(startedAt) }
}

public enum TestEvent: Codable, Sendable {
    case runStarted(configuration: TestConfiguration, date: Date)
    case passStarted(pass: Int)
    case stageStarted(pass: Int, stage: StageKind)
    case progress(StageProgress)
    case sample(ThroughputSample)
    case surfaceSegment(SurfaceSegment)
    case log(LogEntry)
    case issue(TestIssue)
    case diagnostics(DiagnosticsReport)
    case stageFinished(StageResult)
    case passFinished(PassResult)
    case runFinished(RunReport)
}

public enum AppInfo {
    /// Version stamped into the app bundle's Info.plist by the release
    /// pipeline. The `drivetester` helper lives in the bundle's Contents/MacOS
    /// and resolves the same bundle; development builds fall back to "dev".
    public static let version: String = {
        let bundle = Bundle.main
        if bundle.bundlePath.hasSuffix(".app"),
           let v = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !v.isEmpty {
            if let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String, !build.isEmpty, build != "1" {
                return "\(v) (\(build))"
            }
            return v
        }
        return "dev"
    }()
    public static let scratchPrefix = ".OpenDiskTester-"
}
