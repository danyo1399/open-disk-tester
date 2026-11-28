@testable import DriveTesterCore
import Foundation
import XCTest

/// Wraps real file I/O and lets a test tamper with reads and writes.
final class FaultyIO: BlockIO {
    let base: BlockIO
    let hooks: FaultHooks
    var path: String { base.path }
    var isUncached: Bool { base.isUncached }

    init(base: BlockIO, hooks: FaultHooks) {
        self.base = base
        self.hooks = hooks
    }

    func read(into buffer: UnsafeMutableRawPointer, count: Int, at offset: UInt64) throws -> Int {
        if let fail = hooks.failRead, fail(path, offset, count) {
            throw POSIXErrorInfo(code: EIO, operation: "injected read error", path: path)
        }
        let mapped = hooks.mapOffset?(path, offset) ?? offset
        let n = try base.read(into: buffer, count: count, at: mapped)
        hooks.afterRead?(path, buffer, n, offset)
        return n
    }

    func write(from buffer: UnsafeRawPointer, count: Int, at offset: UInt64) throws {
        if let drop = hooks.dropWrite, drop(path, offset, count) { return }
        let mapped = hooks.mapOffset?(path, offset) ?? offset
        try base.write(from: buffer, count: count, at: mapped)
    }

    func sync() throws { try base.sync() }
    func geometry() throws -> DeviceGeometry { try base.geometry() }
    func close() { base.close() }
}

final class FaultHooks: @unchecked Sendable {
    var failRead: ((String, UInt64, Int) -> Bool)?
    var afterRead: ((String, UnsafeMutableRawPointer, Int, UInt64) -> Void)?
    var dropWrite: ((String, UInt64, Int) -> Bool)?
    /// Maps a requested offset to the offset really used (simulates aliasing).
    var mapOffset: ((String, UInt64) -> UInt64)?
}

struct FaultyFactory: IOFactory {
    let hooks: FaultHooks
    func open(path: String, mode: OpenMode) throws -> BlockIO {
        FaultyIO(base: try PosixIOFactory().open(path: path, mode: mode), hooks: hooks)
    }
}

final class EventRecorder: @unchecked Sendable {
    private let lock = Mutex()
    private(set) var events: [TestEvent] = []
    func add(_ e: TestEvent) { lock.withLock { events.append(e) } }
    var issues: [TestIssue] {
        lock.withLock { events.compactMap { if case .issue(let i) = $0 { return i } else { return nil } } }
    }
}

func makeTempDirectory(_ name: String = #function) throws -> String {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("odt-tests-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base.path
}

/// A small but complete configuration that runs in a few seconds.
func smallConfiguration(directory: String, stages: [StageKind] = [.fillVerify, .randomIO, .metadataStress, .flushLatency]) -> TestConfiguration {
    var c = TestConfiguration(driveID: "test", driveName: "Test Drive", testDirectory: directory, rawDevicePath: nil, stages: stages)
    c.fill.fraction = 1
    c.fill.maxBytes = 16 << 20
    c.fill.fileBytes = 4 << 20
    c.fill.chunkBytes = 1 << 20
    c.fill.reserveBytes = 0
    c.randomIO.fileBytes = 4 << 20
    c.randomIO.threads = 2
    c.randomIO.durationSeconds = 30
    c.randomIO.maxOperations = 2000
    c.metadata.directories = 3
    c.metadata.filesPerDirectory = 15
    c.metadata.maxFileBytes = 9000
    c.flush.iterations = 20
    c.monitorDiagnostics = false
    c.seed = 12345
    return c
}

/// Builds a stage context for direct stage tests.
func makeContext(_ config: TestConfiguration, stage: StageKind, io: IOFactory = PosixIOFactory(),
                 scratch: String?, recorder: EventRecorder) -> StageContext {
    StageContext(configuration: config, pass: 1, stage: stage, seed: 0xDEAD_BEEF, io: io, scratchDirectory: scratch,
                 drive: nil, cancellation: CancellationFlag(), sink: EventSink(handler: { recorder.add($0) }),
                 collector: IssueCollector(maxKept: 500), stageIndex: 0, stageCount: 1)
}
