import CDriveKit
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Page-aligned heap buffer suitable for uncached / direct I/O.
public final class AlignedBuffer: @unchecked Sendable {
    public let pointer: UnsafeMutableRawPointer
    public let size: Int

    public init(size: Int, alignment: Int = 16_384) {
        guard let p = dt_aligned_alloc(alignment, size) else {
            fatalError("Unable to allocate \(size) bytes of aligned memory")
        }
        self.pointer = p
        self.size = size
    }

    deinit { dt_aligned_free(pointer) }

    public var raw: UnsafeRawPointer { UnsafeRawPointer(pointer) }
}

public struct DeviceGeometry: Codable, Sendable, Equatable {
    public var blockSize: UInt32
    public var blockCount: UInt64
    public var totalBytes: UInt64 { UInt64(blockSize) * blockCount }
}

public enum OpenMode: Sendable {
    case readOnly
    case readWrite
    /// Create (or truncate) a file for writing and reading.
    case create
}

/// Abstraction over positional block I/O. The default implementation talks
/// to POSIX file descriptors; the test suite substitutes fault-injecting
/// implementations to prove that corruption is detected.
public protocol BlockIO: AnyObject {
    var path: String { get }
    /// `true` when the OS page cache is bypassed for this descriptor.
    var isUncached: Bool { get }
    /// Reads up to `count` bytes. Returns fewer bytes only at end of file.
    func read(into buffer: UnsafeMutableRawPointer, count: Int, at offset: UInt64) throws -> Int
    /// Writes exactly `count` bytes or throws.
    func write(from buffer: UnsafeRawPointer, count: Int, at offset: UInt64) throws
    /// Flushes to stable storage.
    func sync() throws
    func geometry() throws -> DeviceGeometry
    func close()
}

public protocol IOFactory: Sendable {
    func open(path: String, mode: OpenMode) throws -> BlockIO
}

public struct PosixIOFactory: IOFactory {
    public var bypassCache: Bool

    public init(bypassCache: Bool = true) { self.bypassCache = bypassCache }

    public func open(path: String, mode: OpenMode) throws -> BlockIO {
        try PosixBlockIO(path: path, mode: mode, bypassCache: bypassCache)
    }
}

public final class PosixBlockIO: BlockIO {
    public let path: String
    public private(set) var isUncached: Bool
    private var fd: Int32

    public init(path: String, mode: OpenMode, bypassCache: Bool = true) throws {
        self.path = path
        var flags: Int32
        switch mode {
        case .readOnly: flags = O_RDONLY
        case .readWrite: flags = O_RDWR
        case .create: flags = O_RDWR | O_CREAT | O_TRUNC
        }
        #if canImport(Darwin)
        flags |= O_CLOEXEC
        #endif
        var uncached: Int32 = 0
        let descriptor: Int32
        if bypassCache {
            descriptor = dt_open(path, flags, 0o644, &uncached)
        } else {
            descriptor = Glibc_or_Darwin_open(path, flags, 0o644)
        }
        guard descriptor >= 0 else { throw POSIXErrorInfo(operation: "open", path: path) }
        self.fd = descriptor
        self.isUncached = uncached != 0
    }

    deinit { close() }

    public func read(into buffer: UnsafeMutableRawPointer, count: Int, at offset: UInt64) throws -> Int {
        var done = 0
        while done < count {
            let n = pread(fd, buffer + done, count - done, off_t(offset + UInt64(done)))
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXErrorInfo(operation: "read at offset \(offset + UInt64(done))", path: path)
            }
            if n == 0 { break }
            done += n
        }
        return done
    }

    public func write(from buffer: UnsafeRawPointer, count: Int, at offset: UInt64) throws {
        var done = 0
        while done < count {
            let n = pwrite(fd, buffer + done, count - done, off_t(offset + UInt64(done)))
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXErrorInfo(operation: "write at offset \(offset + UInt64(done))", path: path)
            }
            if n == 0 { throw POSIXErrorInfo(code: EIO, operation: "write (zero bytes accepted)", path: path) }
            done += n
        }
    }

    public func sync() throws {
        if dt_full_sync(fd) != 0 { throw POSIXErrorInfo(operation: "flush", path: path) }
    }

    public func geometry() throws -> DeviceGeometry {
        var count: UInt64 = 0
        var size: UInt32 = 0
        if dt_device_geometry(fd, &count, &size) != 0 { throw POSIXErrorInfo(operation: "query geometry", path: path) }
        return DeviceGeometry(blockSize: size, blockCount: count)
    }

    public func close() {
        if fd >= 0 {
            _ = Glibc_or_Darwin_close(fd)
            fd = -1
        }
    }
}

@inline(__always)
private func Glibc_or_Darwin_open(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
    open(path, flags, mode)
}

@inline(__always)
private func Glibc_or_Darwin_close(_ fd: Int32) -> Int32 {
    #if canImport(Darwin)
    return Darwin.close(fd)
    #else
    return Glibc.close(fd)
    #endif
}

/// File system space information for the volume containing `path`.
public struct FileSystemSpace: Sendable {
    public var totalBytes: UInt64
    public var freeBytes: UInt64
    public var availableBytes: UInt64
    public var blockSize: UInt32

    public static func of(path: String) throws -> FileSystemSpace {
        var t: UInt64 = 0, f: UInt64 = 0, a: UInt64 = 0
        var b: UInt32 = 0
        if dt_fs_space(path, &t, &f, &a, &b) != 0 { throw POSIXErrorInfo(operation: "statfs", path: path) }
        return FileSystemSpace(totalBytes: t, freeBytes: f, availableBytes: a, blockSize: b)
    }
}
