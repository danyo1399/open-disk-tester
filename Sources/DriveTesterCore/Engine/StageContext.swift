import Foundation

public struct CancelledError: Error, CustomStringConvertible {
    public init() {}
    public var description: String { "The test was stopped." }
}

public final class CancellationFlag: @unchecked Sendable {
    private let state = Locked(false)
    public init() {}
    public var isCancelled: Bool { state.get() }
    public func cancel() { state.set(true) }
}

/// Serialises events to the handler and throttles high-frequency progress updates.
final class EventSink: @unchecked Sendable {
    private let handler: (TestEvent) -> Void
    // Recursive: a handler may call back into the runner (e.g. cancel()), which emits events.
    private let lock = Mutex(recursive: true)
    private var lastProgress: UInt64 = 0
    private let progressInterval: UInt64

    init(progressInterval: TimeInterval = 0.2, handler: @escaping (TestEvent) -> Void) {
        self.handler = handler
        self.progressInterval = UInt64(progressInterval * 1e9)
    }

    func emit(_ event: TestEvent) {
        lock.withLock { handler(event) }
    }

    func emitProgress(_ p: StageProgress, force: Bool) {
        lock.withLock {
            let now = MonotonicClock.now()
            if force || now &- lastProgress >= progressInterval {
                lastProgress = now
                handler(.progress(p))
            }
        }
    }
}

/// Collects issues for the whole run; caps how many are kept in detail.
final class IssueCollector: @unchecked Sendable {
    private let lock = Mutex()
    private(set) var kept: [TestIssue] = []
    private(set) var counts: [String: Int] = [:]
    private let maxKept: Int

    init(maxKept: Int) { self.maxKept = maxKept }

    /// Returns true when the issue was kept (and should be published).
    func add(_ issue: TestIssue) -> Bool {
        lock.withLock {
            counts[issue.severity.rawValue, default: 0] += 1
            counts["category." + issue.category.rawValue, default: 0] += 1
            // Always keep fatal/error issues up to the cap, keep fewer warnings.
            let limit = issue.severity >= .error ? maxKept : maxKept / 2
            let current = kept.filter { ($0.severity >= .error) == (issue.severity >= .error) }.count
            if current < limit {
                kept.append(issue)
                return true
            }
            return false
        }
    }

    var snapshot: (issues: [TestIssue], counts: [String: Int]) { lock.withLock { (kept, counts) } }

    func count(atLeast severity: IssueSeverity, pass: Int? = nil) -> Int {
        lock.withLock {
            // `counts` is per run; per-pass counting uses kept issues plus stage counters.
            kept.filter { $0.severity >= severity && (pass == nil || $0.pass == pass!) }.count
        }
    }
}

/// Everything a stage needs while it runs.
public final class StageContext: @unchecked Sendable {
    public let configuration: TestConfiguration
    public let pass: Int
    public let stage: StageKind
    /// Seed for this pass; differs between passes so stale data from earlier passes is detected.
    public let seed: UInt64
    public let io: IOFactory
    /// Directory for this run's scratch files (inside the test directory).
    public let scratchDirectory: String?
    public let drive: Drive?

    let cancellation: CancellationFlag
    let sink: EventSink
    let collector: IssueCollector
    let stageIndex: Int
    let stageCount: Int
    let startTime = MonotonicClock.now()

    private let counterLock = Mutex()
    public private(set) var errorCount = 0
    public private(set) var warningCount = 0

    init(configuration: TestConfiguration, pass: Int, stage: StageKind, seed: UInt64, io: IOFactory,
         scratchDirectory: String?, drive: Drive?, cancellation: CancellationFlag, sink: EventSink,
         collector: IssueCollector, stageIndex: Int, stageCount: Int) {
        self.configuration = configuration
        self.pass = pass
        self.stage = stage
        self.seed = seed
        self.io = io
        self.scratchDirectory = scratchDirectory
        self.drive = drive
        self.cancellation = cancellation
        self.sink = sink
        self.collector = collector
        self.stageIndex = stageIndex
        self.stageCount = stageCount
    }

    public var isCancelled: Bool { cancellation.isCancelled }

    public func checkCancelled() throws {
        if cancellation.isCancelled { throw CancelledError() }
    }

    public var elapsedSeconds: Double { MonotonicClock.seconds(since: startTime) }

    public func issue(_ severity: IssueSeverity, _ category: IssueCategory, _ message: String,
                      offset: UInt64? = nil, path: String? = nil) {
        counterLock.withLock {
            if severity >= .error { errorCount += 1 } else if severity == .warning { warningCount += 1 }
        }
        let issue = TestIssue(pass: pass, stage: stage, severity: severity, category: category, message: message,
                              offset: offset, path: path)
        if collector.add(issue) { sink.emit(.issue(issue)) }
    }

    public func log(_ level: LogEntry.Level, _ message: String) {
        sink.emit(.log(LogEntry(level: level, message: "[\(stage.shortName)] \(message)")))
    }

    public func progress(phase: String, fraction: Double, bytesDone: UInt64 = 0, bytesTotal: UInt64 = 0,
                         bytesPerSecond: Double = 0, force: Bool = false) {
        let f = fraction.clamped(0, 1)
        let elapsed = elapsedSeconds
        let eta: Double? = f > 0.01 ? elapsed / f * (1 - f) : nil
        let p = StageProgress(pass: pass, stage: stage, phase: phase, fraction: f,
                              passFraction: ((Double(stageIndex) + f) / Double(max(stageCount, 1))).clamped(0, 1),
                              bytesDone: bytesDone, bytesTotal: bytesTotal, bytesPerSecond: bytesPerSecond,
                              elapsedSeconds: elapsed, etaSeconds: eta)
        sink.emitProgress(p, force: force)
    }

    public func sample(_ s: ThroughputSample) { sink.emit(.sample(s)) }
    public func segment(_ s: SurfaceSegment) { sink.emit(.surfaceSegment(s)) }

    /// Records a latency, raising slow / stall issues.
    public func checkLatency(_ nanos: UInt64, operation: String, offset: UInt64?, path: String? = nil) {
        if nanos >= configuration.stallNanos {
            issue(.error, .stall, "\(operation) stalled for \(ByteFormat.latency(nanos)) – the device may be retrying a failing area",
                  offset: offset, path: path)
        } else if nanos >= configuration.slowIONanos {
            issue(.warning, .slowIO, "\(operation) took \(ByteFormat.latency(nanos))", offset: offset, path: path)
        }
    }
}

/// Common interface for test stages.
public protocol TestStage {
    var kind: StageKind { get }
    func run(_ context: StageContext, result: inout StageResult) throws
}

/// Aggregates data mismatches so that a badly corrupted drive does not
/// produce millions of individual issues.
public struct MismatchAggregator {
    public private(set) var counts: [MismatchKind: Int] = [:]
    public private(set) var total = 0
    public private(set) var firstOffset: UInt64?
    public private(set) var lastOffset: UInt64?
    private let detailLimit: Int

    public init(detailLimit: Int = 25) { self.detailLimit = detailLimit }

    public mutating func add(_ m: UnitMismatch, context: StageContext, path: String?) {
        counts[m.kind, default: 0] += 1
        total += 1
        if firstOffset == nil { firstOffset = m.offset }
        lastOffset = m.offset
        if total <= detailLimit {
            context.issue(.error, .dataMismatch, "Data mismatch at " + m.description, offset: m.offset, path: path)
        }
    }

    public func finish(context: StageContext, result: inout StageResult) {
        guard total > 0 else { return }
        for (k, v) in counts { result.mismatchCounts[k.rawValue] = v }
        let breakdown = counts.sorted { $0.value > $1.value }.map { "\($0.value) × \($0.key.explanation)" }.joined(separator: "; ")
        let bytes = UInt64(total) * UInt64(PatternUnit.size)
        var msg = "\(total) corrupted 4 KiB blocks (\(ByteFormat.string(bytes)))"
        if let f = firstOffset, let l = lastOffset { msg += " between logical offsets \(f) and \(l)" }
        msg += ": " + breakdown
        if total > detailLimit {
            context.issue(.error, .dataMismatch, msg)
        } else {
            result.notes.append(msg)
        }
        if (counts[.misplacedData] ?? 0) > 0 {
            result.notes.append("Address aliasing detected: the drive returned data written to a different location. This is the typical signature of counterfeit flash drives that report more capacity than they really have.")
        }
        if (counts[.staleData] ?? 0) + (counts[.previousPassData] ?? 0) > 0 {
            result.notes.append("Lost writes detected: the drive acknowledged writes but later returned older data.")
        }
    }
}
