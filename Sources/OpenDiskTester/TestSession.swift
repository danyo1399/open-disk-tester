import AppKit
import DriveTesterCore
import Foundation

enum LoopChoice: String, CaseIterable, Identifiable {
    case once, passes, duration, untilFailure
    var id: String { rawValue }
    var title: String {
        switch self {
        case .once: return "Run once"
        case .passes: return "Fixed number of passes"
        case .duration: return "Repeat for a duration"
        case .untilFailure: return "Repeat until failure or stopped"
        }
    }
}

/// State of a test (setup, live progress and results) for one drive.
@MainActor
final class TestSession: ObservableObject {
    enum State: Equatable { case idle, starting, running, stopping, finished }

    @Published private(set) var drive: Drive
    @Published var profile: TestProfile = .standard { didSet { applyProfile() } }
    @Published var configuration: TestConfiguration
    @Published var selectedVolumeID: String? { didSet { updateTestDirectory() } }
    @Published var customFolder: String? { didSet { updateTestDirectory() } }
    @Published var loopChoice: LoopChoice = .once { didSet { updateLoopMode() } }
    @Published var loopPasses: Int = 3 { didSet { updateLoopMode() } }
    @Published var loopHours: Double = 12 { didSet { updateLoopMode() } }
    @Published var eraseConfirmation = ""

    @Published private(set) var state: State = .idle
    @Published private(set) var progress: StageProgress?
    @Published private(set) var currentPass = 0
    @Published private(set) var currentStage: StageKind?
    @Published private(set) var stageStatus: [StageKind: StageStatus] = [:]
    @Published private(set) var passes: [PassResult] = []
    @Published private(set) var issues: [TestIssue] = []
    @Published private(set) var log: [LogEntry] = []
    @Published private(set) var samples: [ThroughputSample] = []
    @Published private(set) var surface: [SurfaceSegment] = []
    @Published private(set) var lastStageResults: [StageKind: StageResult] = [:]
    @Published private(set) var report: RunReport?
    @Published private(set) var errorCount = 0
    @Published private(set) var warningCount = 0
    @Published var errorMessage: String?
    @Published private(set) var startedAt: Date?

    private weak var model: AppModel?
    private var runner: TestRunner?
    private var launcher: PrivilegedTestLauncher?
    private var activity: NSObjectProtocol?

    init(drive: Drive, model: AppModel) {
        self.drive = drive
        self.model = model
        let volume = drive.writableVolumes.first
        configuration = TestProfile.standard.configuration(for: drive, volume: volume)
        selectedVolumeID = volume?.id
    }

    var isActive: Bool { state == .starting || state == .running || state == .stopping }

    var selectedVolume: Volume? { drive.volumes.first { $0.id == selectedVolumeID } }

    func updateDrive(_ d: Drive) {
        guard !isActive else { return }
        drive = d
        if selectedVolumeID != nil && !d.volumes.contains(where: { $0.id == selectedVolumeID }) {
            selectedVolumeID = d.writableVolumes.first?.id
        }
    }

    // MARK: Configuration

    private func applyProfile() {
        let keepSeed = configuration.seed
        configuration = profile.configuration(for: drive, volume: selectedVolume, testDirectory: customFolder)
        configuration.seed = keepSeed
        if profile == .burnIn { loopChoice = .untilFailure } else if loopChoice == .untilFailure { loopChoice = .once }
        updateLoopMode()
    }

    private func updateTestDirectory() {
        configuration.testDirectory = customFolder ?? selectedVolume?.defaultTestDirectory
    }

    private func updateLoopMode() {
        switch loopChoice {
        case .once: configuration.loopMode = .once
        case .passes: configuration.loopMode = .passes(max(1, loopPasses))
        case .duration: configuration.loopMode = .duration(max(0.1, loopHours) * 3600)
        case .untilFailure: configuration.loopMode = .untilFailureOrStopped
        }
    }

    func isStageEnabled(_ s: StageKind) -> Bool { configuration.stages.contains(s) }

    func setStage(_ s: StageKind, enabled: Bool) {
        var set = configuration.stages
        if enabled {
            if !set.contains(s) { set.append(s) }
        } else {
            set.removeAll { $0 == s }
        }
        // Keep a canonical order.
        configuration.stages = StageKind.allCases.filter { set.contains($0) }
    }

    func stageAvailability(_ s: StageKind) -> String? {
        if s.requiresVolume && configuration.testDirectory == nil { return "Needs a mounted, writable volume or a chosen folder." }
        if s.requiresRawDevice && !drive.supportsSurfaceScan { return "Not available for network shares." }
        if s.isDestructive && !drive.allowsDestructiveTests { return "Not allowed on the boot drive or read-only media." }
        return nil
    }

    /// Rough amount of data the plan writes per pass.
    var estimatedWriteBytes: UInt64 {
        var total: UInt64 = 0
        let avail = selectedVolume?.availableBytes ?? (customFolder.flatMap { try? FileSystemSpace.of(path: $0).availableBytes } ?? 0)
        if isStageEnabled(.fillVerify) {
            let usable = avail > configuration.fill.reserveBytes ? avail - configuration.fill.reserveBytes : 0
            var t = UInt64(Double(usable) * configuration.fill.fraction)
            if let m = configuration.fill.maxBytes { t = min(t, m) }
            total += t
        }
        if isStageEnabled(.randomIO) { total += min(configuration.randomIO.fileBytes, avail / 2) }
        if isStageEnabled(.surfaceWrite) { total += drive.capacityBytes * UInt64(max(1, configuration.surface.writePatterns.count)) }
        return total
    }

    var validationErrors: [String] {
        var c = configuration
        c.destructiveConfirmation = eraseConfirmation.trimmingCharacters(in: .whitespaces)
        var errors = c.validationErrors()
        for s in c.stages { if let why = stageAvailability(s) { errors.append("\(s.shortName): \(why)") } }
        return errors
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use for Testing"
        panel.message = "Choose a folder on \(drive.name) where test files may be written."
        if let v = selectedVolume { panel.directoryURL = URL(fileURLWithPath: v.mountPoint) }
        if panel.runModal() == .OK, let url = panel.url { customFolder = url.path }
    }

    // MARK: Running

    func start() {
        guard !isActive else { return }
        var config = configuration
        config.destructiveConfirmation = eraseConfirmation.trimmingCharacters(in: .whitespaces).nilIfBlank
        config.seed = UInt64.random(in: 1...UInt64.max)
        let errors = validationErrors
        guard errors.isEmpty else {
            errorMessage = errors.joined(separator: "\n")
            return
        }
        resetLiveState()
        state = .starting
        startedAt = Date()
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                         reason: "Testing \(drive.name)")
        let drive = self.drive
        let buffer = EventBuffer()
        weak var weakSelf = self
        let handler: (TestEvent) -> Void = { event in
            if buffer.push(event) {
                Task { @MainActor [weakSelf] in
                    for e in buffer.drain() { weakSelf?.handle(e) }
                }
            }
        }

        if config.requiresRoot {
            guard let helper = PrivilegedTestLauncher.defaultHelperPath() else {
                fail("The drivetester helper is missing from the application bundle.")
                return
            }
            let launcher = PrivilegedTestLauncher(configuration: config, drive: drive, helperPath: helper, onEvent: handler) { error in
                Task { @MainActor [weakSelf] in weakSelf?.privilegedFinished(error) }
            }
            self.launcher = launcher
            do {
                try launcher.start()
                appendLog(.info, "Requesting administrator rights for raw device access…")
            } catch {
                fail("\(error)")
            }
        } else {
            let runner = TestRunner(configuration: config, drive: drive, diagnostics: SystemDiagnosticsProvider(), eventHandler: handler)
            self.runner = runner
            state = .running
            let thread = Thread {
                runner.run()
            }
            thread.qualityOfService = .userInitiated
            thread.name = "Open Disk Tester – \(drive.id)"
            thread.start()
        }
    }

    func stop() {
        guard isActive else { return }
        state = .stopping
        runner?.cancel()
        launcher?.stop()
    }

    func reset() {
        guard !isActive else { return }
        state = .idle
        report = nil
    }

    private func fail(_ message: String) {
        errorMessage = message
        state = .idle
        endActivity()
    }

    private func privilegedFinished(_ error: Error?) {
        launcher = nil
        if let error = error {
            if report == nil {
                appendLog(.error, "\(error)")
                errorMessage = "\(error)"
                state = passes.isEmpty ? .idle : .finished
                endActivity()
            }
        }
    }

    private func endActivity() {
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        activity = nil
    }

    private func resetLiveState() {
        progress = nil
        currentPass = 0
        currentStage = nil
        stageStatus = [:]
        passes = []
        issues = []
        log = []
        samples = []
        surface = []
        lastStageResults = [:]
        report = nil
        errorCount = 0
        warningCount = 0
        errorMessage = nil
    }

    private func appendLog(_ level: LogEntry.Level, _ message: String) {
        log.append(LogEntry(level: level, message: message))
        if log.count > 3000 { log.removeFirst(log.count - 3000) }
    }

    private func handle(_ event: TestEvent) {
        switch event {
        case .runStarted:
            if state == .starting { state = .running }
        case .passStarted(let pass):
            currentPass = pass
            stageStatus = [:]
            surface = []
        case .stageStarted(_, let stage):
            if state == .starting { state = .running }
            currentStage = stage
            samples = []
            if stage == .surfaceRead || stage == .surfaceWrite { surface = [] }
        case .progress(let p):
            progress = p
        case .sample(let s):
            samples.append(s)
            if samples.count > 4000 { samples.removeFirst(samples.count - 4000) }
        case .surfaceSegment(let seg):
            if let i = surface.firstIndex(where: { $0.index == seg.index }) {
                surface[i] = seg
            } else {
                surface.append(seg)
            }
        case .log(let entry):
            log.append(entry)
            if log.count > 3000 { log.removeFirst(log.count - 3000) }
        case .issue(let issue):
            issues.append(issue)
            if issue.severity >= .error { errorCount += 1 } else if issue.severity == .warning { warningCount += 1 }
        case .diagnostics(let d):
            model?.updateDiagnostics(d)
        case .stageFinished(let r):
            stageStatus[r.stage] = r.status
            lastStageResults[r.stage] = r
            if let map = r.surfaceMap { surface = map }
        case .passFinished(let p):
            passes.append(p)
        case .runFinished(let r):
            report = r
            state = .finished
            runner = nil
            progress = nil
            endActivity()
            model?.record(r)
            notify(r)
        }
    }

    private func notify(_ r: RunReport) {
        NSApp.requestUserAttention(r.verdict == .failed ? .criticalRequest : .informationalRequest)
        if r.verdict == .failed || r.durationSeconds > 300 { NSSound.beep() }
    }
}

/// Preserves event order between the test thread and the main actor and
/// batches bursts of events into a single UI update.
final class EventBuffer: @unchecked Sendable {
    private let lock = Mutex()
    private var events: [TestEvent] = []
    private var scheduled = false

    /// Returns true when the caller must schedule a drain.
    func push(_ event: TestEvent) -> Bool {
        lock.withLock {
            events.append(event)
            if scheduled { return false }
            scheduled = true
            return true
        }
    }

    func drain() -> [TestEvent] {
        lock.withLock {
            let e = events
            events = []
            scheduled = false
            return e
        }
    }
}

extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespaces).isEmpty ? nil : self }
}
