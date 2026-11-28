import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Formatting

public enum ByteFormat {
    /// Formats a byte count using binary units (KiB, MiB, ...), which is what
    /// drive testing tools conventionally report.
    public static func string(_ bytes: UInt64, decimals: Int = 1) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
        var value = Double(bytes)
        var idx = 0
        while value >= 1024, idx < units.count - 1 {
            value /= 1024
            idx += 1
        }
        if idx == 0 { return "\(bytes) B" }
        return String(format: "%.\(decimals)f %@", value, units[idx])
    }

    /// Decimal (marketing) capacity, e.g. "500.1 GB" – matches Finder.
    public static func decimal(_ bytes: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var value = Double(bytes)
        var idx = 0
        while value >= 1000, idx < units.count - 1 {
            value /= 1000
            idx += 1
        }
        if idx == 0 { return "\(bytes) B" }
        return String(format: "%.1f %@", value, units[idx])
    }

    public static func rate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return "—" }
        let mb = bytesPerSecond / 1_000_000
        if mb >= 1000 { return String(format: "%.2f GB/s", mb / 1000) }
        if mb >= 1 { return String(format: "%.1f MB/s", mb) }
        return String(format: "%.0f KB/s", bytesPerSecond / 1000)
    }

    public static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "—" }
        let s = Int(seconds.rounded())
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        if h > 0 { return String(format: "%dh %02dm %02ds", h, m, sec) }
        if m > 0 { return String(format: "%dm %02ds", m, sec) }
        return String(format: "%.1fs", seconds)
    }

    public static func latency(_ nanos: UInt64) -> String {
        let us = Double(nanos) / 1000
        if us < 1000 { return String(format: "%.0f µs", us) }
        let ms = us / 1000
        if ms < 1000 { return String(format: "%.2f ms", ms) }
        return String(format: "%.2f s", ms / 1000)
    }
}

// MARK: - Time

public enum MonotonicClock {
    /// Monotonic time in nanoseconds.
    @inline(__always)
    public static func now() -> UInt64 {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
    }

    public static func seconds(since start: UInt64) -> Double {
        Double(now() &- start) / 1_000_000_000
    }
}

// MARK: - Synchronisation

/// Minimal mutex wrapper around pthread_mutex usable on Darwin and Linux.
public final class Mutex: @unchecked Sendable {
    private var mutex = pthread_mutex_t()

    /// - Parameter recursive: allow the owning thread to re-acquire the lock
    ///   (used where callbacks may re-enter, e.g. event handlers that cancel a run).
    public init(recursive: Bool = false) {
        if recursive {
            var attr = pthread_mutexattr_t()
            pthread_mutexattr_init(&attr)
            pthread_mutexattr_settype(&attr, Int32(PTHREAD_MUTEX_RECURSIVE))
            pthread_mutex_init(&mutex, &attr)
            pthread_mutexattr_destroy(&attr)
        } else {
            pthread_mutex_init(&mutex, nil)
        }
    }
    deinit { pthread_mutex_destroy(&mutex) }

    @inline(__always)
    public func withLock<T>(_ body: () throws -> T) rethrows -> T {
        pthread_mutex_lock(&mutex)
        defer { pthread_mutex_unlock(&mutex) }
        return try body()
    }
}

/// Thread-safe boxed value.
public final class Locked<Value>: @unchecked Sendable {
    private let lock = Mutex()
    private var value: Value

    public init(_ value: Value) { self.value = value }

    public func get() -> Value { lock.withLock { value } }
    public func set(_ newValue: Value) { lock.withLock { value = newValue } }

    @discardableResult
    public func mutate<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        try lock.withLock { try body(&value) }
    }
}

// MARK: - Errors

public struct POSIXErrorInfo: Error, CustomStringConvertible, Sendable {
    public let code: Int32
    public let operation: String
    public let path: String?

    public init(code: Int32 = errno, operation: String, path: String? = nil) {
        self.code = code
        self.operation = operation
        self.path = path
    }

    public var message: String { String(cString: strerror(code)) }

    public var description: String {
        if let path = path { return "\(operation) failed for \(path): \(message) (errno \(code))" }
        return "\(operation) failed: \(message) (errno \(code))"
    }

    public var isNoSpace: Bool { code == ENOSPC || code == EDQUOT }
    public var isIOError: Bool { code == EIO || code == ENXIO || code == ENODEV }
}

public struct DriveTesterError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

// MARK: - Process execution

public enum Shell {
    public struct Result: Sendable {
        public let status: Int32
        public let stdout: Data
        public let stderr: Data
        public var output: String { String(decoding: stdout, as: UTF8.self) }
        public var errorOutput: String { String(decoding: stderr, as: UTF8.self) }
    }

    /// Runs an executable synchronously and captures its output. Never throws
    /// for a non-zero exit status; callers inspect `status`.
    public static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()

        // Drain pipes concurrently so large outputs cannot dead-lock the child.
        let outBox = Locked(Data()), errBox = Locked(Data())
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            outBox.set(out.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errBox.set(err.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            usleep(10_000)
        }
        if process.isRunning {
            process.terminate()
        }
        process.waitUntilExit()
        group.wait()
        return Result(status: process.terminationStatus, stdout: outBox.get(), stderr: errBox.get())
    }

    public static func firstExecutable(named name: String, in directories: [String]) -> String? {
        for dir in directories {
            let path = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
}

// MARK: - Misc

extension Double {
    func clamped(_ lo: Double, _ hi: Double) -> Double { Swift.min(Swift.max(self, lo), hi) }
}

extension UInt64 {
    func roundedDown(to multiple: UInt64) -> UInt64 { multiple == 0 ? self : (self / multiple) * multiple }
}

public var isRunningAsRoot: Bool { geteuid() == 0 }
