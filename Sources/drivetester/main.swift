import DriveTesterCore
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Output helpers

let isTTY = isatty(STDOUT_FILENO) != 0
var stderrStream = FileHandle.standardError

func printErr(_ s: String) {
    FileHandle.standardError.write(Data((s + "\n").utf8))
}

func fail(_ s: String, code: Int32 = 2) -> Never {
    printErr("error: \(s)")
    exit(code)
}

let usage = """
drivetester \(AppInfo.version) — exhaustive drive testing for internal, USB and network drives

USAGE
  drivetester list [--json]
  drivetester info <drive|path> [--json]
  drivetester test <drive|path> [options]
  drivetester version

DRIVE
  A BSD name (disk4), device path (/dev/disk4), mount point (/Volumes/USB),
  network share mount point, or any folder (tests run inside that folder).

TEST OPTIONS
  --profile <quick|standard|exhaustive|burn-in>   Test plan (default: standard)
  --tests <list>        Comma-separated: fill,random,metadata,flush,surface-read,surface-write
  --loop                Repeat until a failure is found or you press Ctrl-C
  --passes <n>          Run n passes
  --duration <time>     Repeat for a duration, e.g. 90m, 12h, 2d
  --keep-going          In --passes/--duration mode, continue after a failed pass
  --fill <percent>      Percentage of free space to fill (default from profile)
  --max-fill <size>     Cap the amount of data written by the fill test (e.g. 64G)
  --random-time <time>  Random I/O duration (e.g. 5m)
  --threads <n>         Random I/O threads
  --path <dir>          Folder for file-level tests (default: volume root / temp dir)
  --confirm-erase <bsd> Required for surface-write: the BSD name of the disk to ERASE
  --patterns <quick|full> surface-write patterns: stamped random (quick) or 0xAA,0x55,0xFF,0x00 + random (full)
  --scan-start <size>   Surface tests: start offset (default 0)
  --scan-length <size>  Surface tests: only scan this much (default: whole device)
  --report <file.json>  Write the JSON report
  --text <file.txt>     Write the text report
  --no-diagnostics      Do not collect SMART / health data around passes
  --quiet               Only print the final report

Surface tests read or write the raw device and need root (sudo).
Exit status: 0 = passed, 1 = failed, 3 = stopped before completing a pass, 2 = usage/setup error.
"""

struct Args {
    var positional: [String] = []
    var flags: Set<String> = []
    var options: [String: String] = [:]

    static let valueOptions: Set<String> = ["profile", "tests", "passes", "duration", "fill", "max-fill", "random-time",
                                            "threads", "path", "confirm-erase", "report", "text", "session", "seed",
                                            "scan-start", "scan-length", "patterns"]

    init(_ argv: [String]) {
        var i = 0
        while i < argv.count {
            let a = argv[i]
            if a.hasPrefix("--") {
                var name = String(a.dropFirst(2))
                var value: String?
                if let eq = name.firstIndex(of: "=") {
                    value = String(name[name.index(after: eq)...])
                    name = String(name[..<eq])
                }
                if Args.valueOptions.contains(name) {
                    if value == nil {
                        i += 1
                        guard i < argv.count else { fail("--\(name) needs a value") }
                        value = argv[i]
                    }
                    options[name] = value
                } else {
                    flags.insert(name)
                }
            } else {
                positional.append(a)
            }
            i += 1
        }
    }
}

// MARK: - Commands

func listDrives(json: Bool) {
    let drives = DriveDiscovery.discoverDrives()
    if json {
        let data = try! JSONCoding.encoder().encode(drives)
        print(String(decoding: data, as: UTF8.self))
        return
    }
    if drives.isEmpty {
        print("No drives found.")
        return
    }
    for kind in DriveKind.allCases {
        let group = drives.filter { $0.kind == kind }
        guard !group.isEmpty else { continue }
        print("\(kind.displayName):")
        for d in group {
            var tags: [String] = [d.bus.rawValue]
            if d.isBootDrive { tags.append("boot") }
            if d.isSolidState == true { tags.append("SSD") } else if d.isSolidState == false { tags.append("HDD") }
            print("  \(d.id.padding(toLength: max(10, d.id.count), withPad: " ", startingAt: 0)) \(d.name) — \(ByteFormat.decimal(d.capacityBytes)) [\(tags.joined(separator: ", "))]")
            for v in d.volumes {
                print("      \(v.mountPoint)  \(v.name) (\(v.fileSystem), \(ByteFormat.decimal(v.availableBytes)) free\(v.isWritable ? "" : ", read-only"))")
            }
        }
    }
}

func resolveOrFail(_ arg: String) -> DriveResolver.Resolution {
    let drives = DriveDiscovery.discoverDrives()
    guard let r = DriveResolver.resolve(arg, in: drives) else {
        fail("no drive or folder matches '\(arg)'. Run `drivetester list` to see available drives.")
    }
    return r
}

func showInfo(_ arg: String, json: Bool) {
    let r = resolveOrFail(arg)
    let report = SystemDiagnosticsProvider().collect(for: r.drive)
    if json {
        struct Info: Encodable { let drive: Drive; let diagnostics: DiagnosticsReport }
        let data = try! JSONCoding.encoder().encode(Info(drive: r.drive, diagnostics: report))
        print(String(decoding: data, as: UTF8.self))
        return
    }
    let d = r.drive
    print("\(d.name)  (\(d.id))")
    print("  Type: \(d.kind.displayName), \(d.bus.rawValue)\(d.isBootDrive ? ", boot drive" : "")")
    for kv in report.properties where !kv.value.isEmpty { print("  \(kv.key): \(kv.value)") }
    print("")
    print("Health: \(report.grade.rawValue) — SMART \(report.smartStatus.rawValue)\(report.smartSource.map { " via \($0)" } ?? "")")
    if let t = report.temperatureCelsius { print("  Temperature: \(t) °C") }
    if let h = report.powerOnHours { print("  Power-on hours: \(h)") }
    if let c = report.powerCycles { print("  Power cycles: \(c)") }
    if let n = report.nvme {
        print("  NVMe: spare \(n.availableSparePercent)% (threshold \(n.availableSpareThresholdPercent)%), used \(n.percentageUsed)%, media errors \(n.mediaErrors), unsafe shutdowns \(n.unsafeShutdowns)")
        print("        read \(ByteFormat.decimal(UInt64(min(n.bytesRead, Double(UInt64.max))))), written \(ByteFormat.decimal(UInt64(min(n.bytesWritten, Double(UInt64.max)))))")
    }
    if !report.ataAttributes.isEmpty {
        print("  ID  Attribute                              Value Worst Thresh Raw")
        for a in report.ataAttributes {
            let name = a.name.padding(toLength: 38, withPad: " ", startingAt: 0)
            func pad(_ v: String, _ w: Int) -> String { String(repeating: " ", count: max(0, w - v.count)) + v }
            print("  \(pad(String(a.id), 3)) \(name) \(pad(String(a.current), 5)) \(pad(String(a.worst), 5)) \(pad(a.threshold.map(String.init) ?? "-", 6)) \(a.displayRaw)")
        }
    }
    if let s = report.ioStatistics {
        print("  I/O since attach: read \(ByteFormat.decimal(s.bytesRead)), written \(ByteFormat.decimal(s.bytesWritten)), errors r/w \(s.readErrors)/\(s.writeErrors), retries r/w \(s.readRetries)/\(s.writeRetries)")
    }
    if let net = report.network {
        for kv in net.attributes { print("  \(kv.key): \(kv.value)") }
        if let l = net.probeLatency { print("  Metadata latency: \(l.oneLine)") }
    }
    for f in report.findings { print("  [\(f.severity.rawValue.uppercased())] \(f.title)\(f.detail.isEmpty ? "" : " — \(f.detail)")") }
    for n in report.notes { print("  note: \(n)") }
}

// Signal-safe interrupt handling: the handler only bumps a counter; a watcher
// thread performs the (lock-taking) cancellation.
var activeRunner: TestRunner?
var interruptCount: Int32 = 0

func installInterruptHandler() {
    signal(SIGINT) { _ in
        interruptCount += 1
        if interruptCount >= 2 { _exit(130) }
    }
    let watcher = Thread {
        var handled: Int32 = 0
        while true {
            Thread.sleep(forTimeInterval: 0.1)
            if interruptCount > handled {
                handled = interruptCount
                activeRunner?.cancel()
                printErr("\nStopping after the current operation… (press Ctrl-C again to abort immediately)")
            }
        }
    }
    watcher.start()
}

final class ConsolePrinter: @unchecked Sendable {
    let quiet: Bool
    private var lastLineLength = 0
    private var lastProgressPrint = Date.distantPast

    init(quiet: Bool) { self.quiet = quiet }

    func clearLine() {
        if isTTY && lastLineLength > 0 {
            print("\r" + String(repeating: " ", count: lastLineLength) + "\r", terminator: "")
            lastLineLength = 0
        }
    }

    func handle(_ event: TestEvent) {
        guard !quiet else { return }
        switch event {
        case .progress(let p):
            let pct = String(format: "%5.1f%%", p.fraction * 100)
            var line = "  pass \(p.pass) · \(p.stage.shortName) · \(p.phase) \(pct)"
            if p.bytesPerSecond > 0 { line += " · \(ByteFormat.rate(p.bytesPerSecond))" }
            if let eta = p.etaSeconds { line += " · ETA \(ByteFormat.duration(eta))" }
            if isTTY {
                clearLine()
                print(line, terminator: "")
                fflush(stdout)
                lastLineLength = line.count
            } else if Date().timeIntervalSince(lastProgressPrint) > 30 {
                print(line)
                lastProgressPrint = Date()
            }
        case .log(let entry):
            clearLine()
            print("[\(entry.level.rawValue)] \(entry.message)")
        case .issue(let issue):
            clearLine()
            print("  \(issue.severity == .warning ? "⚠" : "✘") \(issue.severity.rawValue.uppercased()): \(issue.message)")
        case .stageFinished(let r):
            clearLine()
            for m in r.metrics { print("      \(m.name): \(m.value)") }
        default:
            break
        }
    }
}

func runTest(_ args: Args) {
    guard let target = args.positional.dropFirst().first ?? args.options["path"] else {
        fail("test needs a drive or folder. Run `drivetester list`.")
    }
    let resolution = resolveOrFail(target)
    var profile = TestProfile.standard
    if let name = args.options["profile"] {
        guard let p = ValueParser.profile(name) else { fail("unknown profile '\(name)'") }
        profile = p
    }
    let testDir = args.options["path"] ?? resolution.testDirectory
    var config = profile.configuration(for: resolution.drive, volume: resolution.volume, testDirectory: testDir)

    if let list = args.options["tests"] {
        var stages: [StageKind] = []
        for name in list.split(separator: ",") {
            guard let st = ValueParser.stage(String(name)) else { fail("unknown test '\(name)'") }
            stages.append(st)
        }
        config.stages = stages
    }
    if args.flags.contains("loop") { config.loopMode = .untilFailureOrStopped }
    if let p = args.options["passes"] {
        guard let n = Int(p), n > 0 else { fail("--passes needs a positive number") }
        config.loopMode = .passes(n)
    }
    if let d = args.options["duration"] {
        guard let s = ValueParser.seconds(d), s > 0 else { fail("cannot parse duration '\(d)'") }
        config.loopMode = .duration(s)
    }
    if args.flags.contains("keep-going") { config.stopOnFailure = false }
    if let f = args.options["fill"] {
        guard let v = Double(f.replacingOccurrences(of: "%", with: "")), v > 0, v <= 100 else { fail("--fill must be 1-100") }
        config.fill.fraction = v / 100
        if args.options["max-fill"] == nil { config.fill.maxBytes = nil }
    }
    if let m = args.options["max-fill"] {
        guard let b = ValueParser.bytes(m) else { fail("cannot parse size '\(m)'") }
        config.fill.maxBytes = b
    }
    if let t = args.options["random-time"] {
        guard let s = ValueParser.seconds(t) else { fail("cannot parse duration '\(t)'") }
        config.randomIO.durationSeconds = s
    }
    if let t = args.options["threads"], let n = Int(t) { config.randomIO.threads = n }
    if let seed = args.options["seed"], let s = UInt64(seed) { config.seed = s }
    if let v = args.options["scan-start"] {
        guard let b = ValueParser.bytes(v) else { fail("cannot parse size '\(v)'") }
        config.surface.startOffset = b
    }
    if let v = args.options["scan-length"] {
        guard let b = ValueParser.bytes(v), b > 0 else { fail("cannot parse size '\(v)'") }
        config.surface.length = b
    }
    if let v = args.options["patterns"] {
        switch v.lowercased() {
        case "quick", "stamped", "random": config.surface.writePatterns = [.stamped]
        case "full", "all", "exhaustive": config.surface.writePatterns = SurfacePattern.exhaustiveSequence
        default: fail("--patterns must be quick or full")
        }
    }
    config.destructiveConfirmation = args.options["confirm-erase"]
    if args.flags.contains("no-diagnostics") { config.monitorDiagnostics = false }

    if config.isDestructive {
        guard resolution.drive.allowsDestructiveTests else { fail("destructive tests are not allowed on \(resolution.drive.id) (boot, network or read-only drive)") }
        printErr("WARNING: surface-write will ERASE ALL DATA on \(resolution.drive.id) (\(resolution.drive.name), \(ByteFormat.decimal(resolution.drive.capacityBytes))).")
    }

    let printer = ConsolePrinter(quiet: args.flags.contains("quiet"))
    let diagnostics: DiagnosticsProviding? = config.monitorDiagnostics ? SystemDiagnosticsProvider() : nil
    let runner = TestRunner(configuration: config, drive: resolution.drive, diagnostics: diagnostics) { event in
        printer.handle(event)
    }
    #if os(macOS)
    if config.isDestructive, let bsd = resolution.drive.bsdName {
        runner.prepare = { _ in _ = try DiskUtil.unmountDisk(bsd) }
    }
    #endif
    activeRunner = runner
    installInterruptHandler()
    if !printer.quiet {
        print("Testing \(resolution.drive.name) (\(resolution.drive.id)) — profile \(profile.displayName). Press Ctrl-C to stop.")
    }
    let report = runner.run()
    printer.clearLine()
    print(ReportFormatter.text(report))
    writeReports(report, args)
    exit(exitCode(for: report))
}

func writeReports(_ report: RunReport, _ args: Args) {
    if let path = args.options["report"] {
        do {
            try ReportFormatter.json(report).write(to: URL(fileURLWithPath: path))
        } catch {
            printErr("could not write report: \(error)")
        }
    }
    if let path = args.options["text"] {
        try? ReportFormatter.text(report).write(toFile: path, atomically: true, encoding: .utf8)
    }
}

func exitCode(for report: RunReport) -> Int32 {
    switch report.verdict {
    case .passed, .passedWithWarnings: return 0
    case .failed: return 1
    case .cancelled: return 3
    case .error: return 2
    }
}

/// Privileged helper mode, launched by the app with administrator rights.
func runHelper(_ args: Args) {
    guard let dir = args.options["session"] else { fail("helper needs --session") }
    let session = HelperSession(directory: URL(fileURLWithPath: dir))
    let decoder = JSONCoding.decoder()
    guard let configData = try? Data(contentsOf: session.configURL),
          let config = try? decoder.decode(TestConfiguration.self, from: configData) else {
        fail("cannot read session configuration")
    }
    let drive = (try? Data(contentsOf: session.driveURL)).flatMap { try? decoder.decode(Drive.self, from: $0) }
    try? "\(getpid())".write(to: session.pidURL, atomically: true, encoding: .utf8)
    let writer: EventLogWriter
    do {
        writer = try EventLogWriter(url: session.eventsURL)
    } catch {
        fail("cannot open event log: \(error)")
    }
    let diagnostics: DiagnosticsProviding? = config.monitorDiagnostics ? SystemDiagnosticsProvider() : nil
    let runner = TestRunner(configuration: config, drive: drive, diagnostics: diagnostics) { writer.write($0) }
    #if os(macOS)
    if config.isDestructive, let bsd = drive?.bsdName {
        runner.prepare = { _ in _ = try DiskUtil.unmountDisk(bsd) }
    }
    #endif
    // Watchdog: stop when asked, or when the app stops sending heartbeats.
    let watchdog = Thread {
        while true {
            Thread.sleep(forTimeInterval: 0.5)
            if session.stopRequested {
                runner.cancel()
            } else if session.heartbeatAge > HelperSession.heartbeatTimeout {
                runner.cancel()
            }
        }
    }
    watchdog.start()
    let report = runner.run()
    try? ReportFormatter.json(report).write(to: session.reportURL)
    exit(exitCode(for: report))
}

// MARK: - Main

let argv = Array(CommandLine.arguments.dropFirst())
let args = Args(argv)
switch args.positional.first ?? "" {
case "list", "ls":
    listDrives(json: args.flags.contains("json"))
case "info":
    guard let target = args.positional.dropFirst().first else { fail("info needs a drive") }
    showInfo(target, json: args.flags.contains("json"))
case "test", "run":
    runTest(args)
case "helper":
    runHelper(args)
case "version", "--version":
    print("drivetester \(AppInfo.version)")
case "" where args.flags.contains("version"):
    print("drivetester \(AppInfo.version)")
default:
    print(usage)
    exit(args.positional.isEmpty && (args.flags.contains("help") || args.flags.contains("h")) ? 0 : (args.positional.isEmpty ? 0 : 2))
}
