import Foundation

/// File-based protocol between the app and the `drivetester` helper when the
/// helper runs with administrator rights (raw device access requires root).
///
/// The app creates a session directory it owns containing `config.json`,
/// launches the helper as root (via the standard macOS administrator
/// authentication prompt) and then:
///
/// * tails `events.jsonl` – one JSON-encoded `TestEvent` per line;
/// * creates `stop` to request cancellation;
/// * touches `heartbeat` every few seconds. If the heartbeat goes stale
///   (app quit or crashed) the helper stops the test on its own, so a root
///   process never keeps hammering a drive unattended.
public struct HelperSession: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public var configURL: URL { directory.appendingPathComponent("config.json") }
    public var driveURL: URL { directory.appendingPathComponent("drive.json") }
    public var eventsURL: URL { directory.appendingPathComponent("events.jsonl") }
    public var stopURL: URL { directory.appendingPathComponent("stop") }
    public var heartbeatURL: URL { directory.appendingPathComponent("heartbeat") }
    public var pidURL: URL { directory.appendingPathComponent("helper.pid") }
    public var reportURL: URL { directory.appendingPathComponent("report.json") }

    public static let heartbeatTimeout: TimeInterval = 45

    public static func create() throws -> HelperSession {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("OpenDiskTester", isDirectory: true)
        let dir = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        let session = HelperSession(directory: dir)
        FileManager.default.createFile(atPath: session.eventsURL.path, contents: nil, attributes: [.posixPermissions: 0o644])
        session.touchHeartbeat()
        return session
    }

    public func touchHeartbeat() {
        let now = Data("\(Date().timeIntervalSince1970)".utf8)
        try? now.write(to: heartbeatURL)
    }

    public var heartbeatAge: TimeInterval {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: heartbeatURL.path),
              let date = attrs[.modificationDate] as? Date else { return .infinity }
        return Date().timeIntervalSince(date)
    }

    public var stopRequested: Bool { FileManager.default.fileExists(atPath: stopURL.path) }

    public func requestStop() {
        FileManager.default.createFile(atPath: stopURL.path, contents: Data("stop".utf8))
    }

    public func cleanup() { try? FileManager.default.removeItem(at: directory) }
}

/// Appends events to the JSON-lines log (used by the helper).
public final class EventLogWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = Mutex()
    private let encoder = JSONCoding.encoder(pretty: false)

    public init(url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o644])
        }
        handle = try FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
    }

    public func write(_ event: TestEvent) {
        guard var data = try? encoder.encode(event) else { return }
        data.append(0x0A)
        lock.withLock { handle.write(data) }
    }

    deinit { try? handle.close() }
}

/// Incrementally reads new complete lines from a growing JSON-lines file.
public final class EventLogReader: @unchecked Sendable {
    private let url: URL
    private var offset: UInt64 = 0
    private var pending = Data()
    private let decoder = JSONCoding.decoder()

    public init(url: URL) { self.url = url }

    public func readNewEvents() -> [TestEvent] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        h.seek(toFileOffset: offset)
        let data = h.readDataToEndOfFile()
        offset += UInt64(data.count)
        pending.append(data)
        var events: [TestEvent] = []
        while let nl = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<nl]
            pending.removeSubrange(pending.startIndex...nl)
            if line.isEmpty { continue }
            if let e = try? decoder.decode(TestEvent.self, from: Data(line)) { events.append(e) }
        }
        return events
    }
}
