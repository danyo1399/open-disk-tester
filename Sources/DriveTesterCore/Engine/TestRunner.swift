import Foundation

/// Runs a test plan, optionally in a loop, and produces a `RunReport`.
///
/// `run()` is synchronous and should be called on a background thread;
/// `cancel()` may be called from any thread. Events are delivered on the
/// calling thread of `run()` (or stage worker threads), serialised.
public final class TestRunner: @unchecked Sendable {
    public let configuration: TestConfiguration
    public let drive: Drive?
    private let diagnostics: DiagnosticsProviding?
    private let io: IOFactory
    private let cancellation = CancellationFlag()
    private let sink: EventSink
    private let collector: IssueCollector
    private let runID = String(UUID().uuidString.prefix(8))

    /// Called before the first pass (e.g. to unmount a disk before a destructive test).
    public var prepare: ((TestConfiguration) throws -> Void)?
    /// Called after the run, even when cancelled (e.g. to remount).
    public var finish: ((TestConfiguration) -> Void)?
    /// Stage implementations; overridable for testing.
    public var stageFactory: (StageKind) -> TestStage = TestRunner.defaultStage

    public init(configuration: TestConfiguration, drive: Drive? = nil, diagnostics: DiagnosticsProviding? = nil,
                io: IOFactory = PosixIOFactory(), eventHandler: @escaping (TestEvent) -> Void) {
        self.configuration = configuration
        self.drive = drive
        self.diagnostics = diagnostics
        self.io = io
        self.sink = EventSink(handler: eventHandler)
        self.collector = IssueCollector(maxKept: configuration.maxReportedIssues)
    }

    public static func defaultStage(_ kind: StageKind) -> TestStage {
        switch kind {
        case .fillVerify: return FillVerifyStage()
        case .randomIO: return RandomIOStage()
        case .metadataStress: return MetadataStressStage()
        case .flushLatency: return FlushLatencyStage()
        case .surfaceRead: return SurfaceReadStage()
        case .surfaceWrite: return SurfaceWriteStage()
        }
    }

    public func cancel() {
        if !cancellation.isCancelled {
            cancellation.cancel()
            sink.emit(.log(LogEntry(level: .info, message: "Stop requested – finishing the current operation…")))
        }
    }

    public var isCancelled: Bool { cancellation.isCancelled }

    private func log(_ level: LogEntry.Level, _ message: String) {
        sink.emit(.log(LogEntry(level: level, message: message)))
    }

    private func runIssue(_ pass: Int, _ severity: IssueSeverity, _ category: IssueCategory, _ message: String) {
        let issue = TestIssue(pass: pass, stage: nil, severity: severity, category: category, message: message)
        if collector.add(issue) { sink.emit(.issue(issue)) }
    }

    @discardableResult
    public func run() -> RunReport {
        let start = Date()
        let config = configuration
        sink.emit(.runStarted(configuration: config, date: start))
        log(.info, "Open Disk Tester \(AppInfo.version) – testing \(config.driveName)")
        log(.info, "Plan: " + config.stages.map(\.displayName).joined(separator: ", ") + " · " + config.loopMode.description)

        let problems = config.validationErrors()
        if !problems.isEmpty {
            for p in problems { runIssue(0, .fatal, .configuration, p) }
            return finishReport(start: start, passes: [], failedPasses: 0, completedPasses: 0, before: nil, after: nil,
                                forcedVerdict: .error, reasons: problems)
        }
        if config.requiresRoot && !isRunningAsRoot {
            let msg = "Surface tests need administrator privileges (run with sudo or start the test from the app, which asks for your password)."
            runIssue(0, .fatal, .environment, msg)
            return finishReport(start: start, passes: [], failedPasses: 0, completedPasses: 0, before: nil, after: nil,
                                forcedVerdict: .error, reasons: [msg])
        }

        // Scratch directory for file-level stages.
        var scratch: String?
        if let dir = config.testDirectory, config.stages.contains(where: { $0.requiresVolume }) {
            removeStaleScratchDirectories(in: dir)
            let path = (dir as NSString).appendingPathComponent(AppInfo.scratchPrefix + runID)
            do {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                scratch = path
                log(.info, "Scratch directory: \(path)")
            } catch {
                let msg = "Cannot create a scratch directory in \(dir): \(error.localizedDescription)"
                runIssue(0, .fatal, .fileSystem, msg)
                return finishReport(start: start, passes: [], failedPasses: 0, completedPasses: 0, before: nil, after: nil,
                                    forcedVerdict: .error, reasons: [msg])
            }
        }
        defer {
            if let s = scratch, !config.fill.keepFiles { try? FileManager.default.removeItem(atPath: s) }
        }

        do {
            try prepare?(config)
        } catch {
            let msg = "Preparing the drive failed: \(error)"
            runIssue(0, .fatal, .environment, msg)
            finish?(config)
            return finishReport(start: start, passes: [], failedPasses: 0, completedPasses: 0, before: nil, after: nil,
                                forcedVerdict: .error, reasons: [msg])
        }
        defer { finish?(config) }

        var baseline: DiagnosticsReport?
        if config.monitorDiagnostics, let d = drive, let provider = diagnostics {
            baseline = provider.collect(for: d)
            if let b = baseline {
                sink.emit(.diagnostics(b))
                for f in b.findings where f.severity >= .warning {
                    runIssue(0, f.severity == .fatal ? .error : .warning, .smart, "Before testing: \(f.title). \(f.detail)")
                }
            }
        }
        var previous = baseline
        var latest = baseline

        var passes: [PassResult] = []
        var completed = 0
        var failed = 0
        var pass = 0
        let loopStart = Date()

        loop: while !cancellation.isCancelled {
            pass += 1
            let passStart = Date()
            sink.emit(.passStarted(pass: pass))
            log(.info, "Pass \(pass) started")
            let passSeed = splitmix(config.seed &+ UInt64(pass) &* 0x9E37_79B9_7F4A_7C15)
            var stageResults: [StageResult] = []
            var passCancelled = false

            for (index, kind) in config.stages.enumerated() {
                if cancellation.isCancelled {
                    passCancelled = true
                    break
                }
                let result = runStage(kind, index: index, pass: pass, seed: passSeed, scratch: scratch)
                stageResults.append(result)
                sink.emit(.stageFinished(result))
                if result.status == .cancelled {
                    passCancelled = true
                    break
                }
            }

            // Compare health snapshots after each pass.
            var findings: [String] = []
            var diagnosticsFailed = false
            if config.monitorDiagnostics, let d = drive, let provider = diagnostics {
                let now = provider.collect(for: d)
                sink.emit(.diagnostics(now))
                if let prev = previous {
                    for f in HealthAssessment.degradation(from: prev, to: now) {
                        let text = f.detail.isEmpty ? f.title : "\(f.title): \(f.detail)"
                        findings.append(text)
                        if f.severity >= .error { diagnosticsFailed = true }
                        runIssue(pass, f.severity, f.severity >= .error ? .smart : .ioStatistics, text)
                    }
                }
                previous = now
                latest = now
            }

            let anyFailed = stageResults.contains { $0.status == .failed } || diagnosticsFailed
            let anyWarning = stageResults.contains { $0.status == .warning } || !findings.isEmpty
            let status: StageStatus = anyFailed ? .failed : (passCancelled ? .cancelled : (anyWarning ? .warning : .passed))
            let pr = PassResult(pass: pass, status: status, startedAt: passStart,
                                durationSeconds: Date().timeIntervalSince(passStart), stages: stageResults,
                                diagnosticsFindings: findings)
            passes.append(pr)
            sink.emit(.passFinished(pr))
            log(anyFailed ? .error : .info, "Pass \(pass) finished: \(status.rawValue) in \(ByteFormat.duration(pr.durationSeconds))")

            if anyFailed { failed += 1 }
            if !passCancelled { completed += 1 }
            if passCancelled { break loop }
            if anyFailed && (config.stopOnFailure || config.loopMode == .untilFailureOrStopped) { break loop }

            switch config.loopMode {
            case .once:
                break loop
            case .passes(let n):
                if pass >= n { break loop }
            case .duration(let seconds):
                if Date().timeIntervalSince(loopStart) >= seconds { break loop }
            case .untilFailureOrStopped:
                continue loop
            }
        }

        return finishReport(start: start, passes: passes, failedPasses: failed, completedPasses: completed,
                            before: baseline, after: latest, forcedVerdict: nil, reasons: [])
    }

    private func runStage(_ kind: StageKind, index: Int, pass: Int, seed: UInt64, scratch: String?) -> StageResult {
        sink.emit(.stageStarted(pass: pass, stage: kind))
        log(.info, "Pass \(pass): \(kind.displayName)")
        let ctx = StageContext(configuration: configuration, pass: pass, stage: kind, seed: seed, io: io,
                               scratchDirectory: scratch, drive: drive, cancellation: cancellation, sink: sink,
                               collector: collector, stageIndex: index, stageCount: configuration.stages.count)
        let started = Date()
        var result = StageResult(stage: kind, pass: pass, status: .passed, startedAt: started, durationSeconds: 0)
        let stage = stageFactory(kind)
        var cancelled = false
        do {
            try stage.run(ctx, result: &result)
        } catch is CancelledError {
            cancelled = true
        } catch {
            ctx.issue(.fatal, .other, "\(kind.displayName) aborted: \(error)")
        }
        result.durationSeconds = Date().timeIntervalSince(started)
        result.errorCount = ctx.errorCount
        result.warningCount = ctx.warningCount
        if result.status != .skipped {
            if ctx.errorCount > 0 {
                result.status = .failed
            } else if cancelled {
                result.status = .cancelled
            } else if ctx.warningCount > 0 {
                result.status = .warning
            } else {
                result.status = .passed
            }
        }
        if result.throughput.count > 400 {
            let step = Double(result.throughput.count) / 400
            result.throughput = (0..<400).map { result.throughput[Int(Double($0) * step)] }
        }
        ctx.progress(phase: "Done", fraction: 1, force: true)
        log(result.status == .failed ? .error : .info,
            "\(kind.shortName): \(result.status.rawValue) (\(ctx.errorCount) errors, \(ctx.warningCount) warnings) in \(ByteFormat.duration(result.durationSeconds))")
        return result
    }

    private func removeStaleScratchDirectories(in dir: String) {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
        for item in items where item.hasPrefix(AppInfo.scratchPrefix) {
            let path = (dir as NSString).appendingPathComponent(item)
            if (try? FileManager.default.removeItem(atPath: path)) != nil {
                log(.info, "Removed leftover scratch data from an earlier run: \(path)")
            }
        }
    }

    private func finishReport(start: Date, passes: [PassResult], failedPasses: Int, completedPasses: Int,
                              before: DiagnosticsReport?, after: DiagnosticsReport?, forcedVerdict: Verdict?,
                              reasons: [String]) -> RunReport {
        let snapshot = collector.snapshot
        var verdict: Verdict
        var why = reasons
        if let v = forcedVerdict {
            verdict = v
        } else {
            let errors = (snapshot.counts["error"] ?? 0) + (snapshot.counts["fatal"] ?? 0)
            let warnings = snapshot.counts["warning"] ?? 0
            if failedPasses > 0 || errors > 0 {
                verdict = .failed
                why.append("\(failedPasses) of \(passes.count) passes failed with \(errors) errors.")
            } else if completedPasses == 0 {
                verdict = .cancelled
                why.append("The test was stopped before a full pass completed.")
            } else if warnings > 0 {
                verdict = .passedWithWarnings
                why.append("\(completedPasses) passes completed without data errors, with \(warnings) warnings.")
            } else {
                verdict = .passed
                why.append("\(completedPasses) passes completed with no errors or warnings.")
            }
            let health = after ?? before
            if let h = health {
                if h.findings.contains(where: { $0.severity == .fatal }) {
                    verdict = .failed
                    why.append("The drive's own health status reports a failure.")
                } else if verdict == .passed, h.findings.contains(where: { $0.severity >= .warning }) {
                    verdict = .passedWithWarnings
                    why.append("Health diagnostics reported warnings.")
                }
            }
            if cancellation.isCancelled && completedPasses > 0 {
                why.append("Stopped by user after \(completedPasses) complete passes.")
            }
        }
        let report = RunReport(drive: drive, configuration: configuration, startedAt: start, endedAt: Date(),
                               passesCompleted: completedPasses, passesFailed: failedPasses,
                               stoppedByUser: cancellation.isCancelled, verdict: verdict, verdictReasons: why,
                               passes: passes, issues: snapshot.issues, totalIssueCounts: snapshot.counts,
                               diagnosticsBefore: before, diagnosticsAfter: after)
        log(verdict == .failed ? .error : .info, "Result: \(verdict.title)")
        sink.emit(.runFinished(report))
        return report
    }
}
