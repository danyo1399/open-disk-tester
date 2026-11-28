#if os(macOS)
import Foundation

/// Runs a test plan through the `drivetester` helper with administrator
/// rights. macOS shows its standard authentication dialog; the helper then
/// streams events back through the file protocol described in `HelperSession`.
public final class PrivilegedTestLauncher: @unchecked Sendable {
    public enum LaunchError: Error, CustomStringConvertible {
        case helperMissing
        case authorizationCancelled
        case launchFailed(String)
        case helperExited(String)

        public var description: String {
            switch self {
            case .helperMissing: return "The drivetester helper was not found next to the application."
            case .authorizationCancelled: return "Administrator authorisation was cancelled."
            case .launchFailed(let s): return "Could not start the privileged helper: \(s)"
            case .helperExited(let s): return "The privileged helper stopped unexpectedly. \(s)"
            }
        }
    }

    private let configuration: TestConfiguration
    private let drive: Drive?
    private let helperPath: String
    private let onEvent: (TestEvent) -> Void
    private let onExit: (Error?) -> Void
    private let queue = DispatchQueue(label: "OpenDiskTester.PrivilegedLauncher")
    private var session: HelperSession?
    private var reader: EventLogReader?
    private var timer: DispatchSourceTimer?
    private var lastHeartbeat = Date.distantPast
    private var finished = false
    private var launchedAt = Date()

    /// Locates the helper executable: next to the main executable (app bundle
    /// `Contents/MacOS` or the SwiftPM build directory) or in `Contents/Resources`.
    public static func defaultHelperPath() -> String? {
        var candidates: [String] = []
        if let exe = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(exe.appendingPathComponent("drivetester").path)
        }
        if let res = Bundle.main.resourceURL { candidates.append(res.appendingPathComponent("drivetester").path) }
        if let aux = Bundle.main.url(forAuxiliaryExecutable: "drivetester") { candidates.append(aux.path) }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public init(configuration: TestConfiguration, drive: Drive?, helperPath: String,
                onEvent: @escaping (TestEvent) -> Void, onExit: @escaping (Error?) -> Void) {
        self.configuration = configuration
        self.drive = drive
        self.helperPath = helperPath
        self.onEvent = onEvent
        self.onExit = onExit
    }

    public func start() throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else { throw LaunchError.helperMissing }
        let s = try HelperSession.create()
        session = s
        let enc = JSONCoding.encoder()
        try enc.encode(configuration).write(to: s.configURL)
        if let d = drive { try enc.encode(d).write(to: s.driveURL) }
        reader = EventLogReader(url: s.eventsURL)

        let log = s.directory.appendingPathComponent("helper.log").path
        let command = "\(Self.shellQuote(helperPath)) helper --session \(Self.shellQuote(s.directory.path)) > \(Self.shellQuote(log)) 2>&1 &"
        let script = "do shell script \"\(Self.appleScriptEscape(command))\" with administrator privileges with prompt \"Open Disk Tester needs administrator rights to read the raw device for a surface test.\""

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let err = Pipe()
        process.standardError = err
        process.standardOutput = Pipe()
        process.terminationHandler = { [weak self] p in
            guard let self = self else { return }
            let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            self.queue.async {
                if p.terminationStatus != 0 {
                    self.finish(error: message.contains("-128") ? LaunchError.authorizationCancelled
                                                                : LaunchError.launchFailed(message.trimmingCharacters(in: .whitespacesAndNewlines)))
                } else {
                    self.launchedAt = Date()
                    self.startPolling()
                }
            }
        }
        try process.run()
    }

    /// Asks the helper to stop after the current operation.
    public func stop() {
        session?.requestStop()
    }

    private func startPolling() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(250))
        t.setEventHandler { [weak self] in self?.poll() }
        timer = t
        t.resume()
    }

    private func poll() {
        guard let s = session, let reader = reader, !finished else { return }
        if Date().timeIntervalSince(lastHeartbeat) > 5 {
            s.touchHeartbeat()
            lastHeartbeat = Date()
        }
        for event in reader.readNewEvents() {
            onEvent(event)
            if case .runFinished = event {
                finish(error: nil)
                return
            }
        }
        // Detect a helper that died without reporting.
        if Date().timeIntervalSince(launchedAt) > 10 {
            let alive: Bool
            if let pidText = try? String(contentsOf: s.pidURL, encoding: .utf8),
               let pid = Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)) {
                alive = kill(pid, 0) == 0 || errno == EPERM
            } else {
                alive = false
            }
            if !alive {
                // Drain anything written just before exit.
                for event in reader.readNewEvents() {
                    onEvent(event)
                    if case .runFinished = event {
                        finish(error: nil)
                        return
                    }
                }
                let logText = (try? String(contentsOf: s.directory.appendingPathComponent("helper.log"), encoding: .utf8)) ?? ""
                finish(error: LaunchError.helperExited(String(logText.suffix(2000))))
            }
        }
    }

    private func finish(error: Error?) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        timer = nil
        let s = session
        onExit(error)
        queue.asyncAfter(deadline: .now() + 2) { s?.cleanup() }
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScriptEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
#endif
