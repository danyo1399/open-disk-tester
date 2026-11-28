@testable import DriveTesterCore
import Foundation
import XCTest

final class EngineTests: XCTestCase {
    var dir: String!

    override func setUpWithError() throws {
        dir = try makeTempDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: dir)
    }

    func testFullPlanPassesOnHealthyStorage() throws {
        let recorder = EventRecorder()
        let runner = TestRunner(configuration: smallConfiguration(directory: dir)) { recorder.add($0) }
        let report = runner.run()
        XCTAssertEqual(report.verdict, .passed, report.issues.map(\.message).joined(separator: "\n"))
        XCTAssertEqual(report.passesCompleted, 1)
        XCTAssertEqual(report.passes.first?.stages.count, 4)
        let fill = try XCTUnwrap(report.passes.first?.stages.first { $0.stage == .fillVerify })
        XCTAssertEqual(fill.bytesWritten, 16 << 20)
        XCTAssertEqual(fill.bytesVerified, 16 << 20)
        let random = try XCTUnwrap(report.passes.first?.stages.first { $0.stage == .randomIO })
        XCTAssertGreaterThan(random.readLatency?.count ?? 0, 0)
        XCTAssertGreaterThan(random.writeLatency?.count ?? 0, 0)
        // Scratch data is cleaned up.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasPrefix(AppInfo.scratchPrefix) }
        XCTAssertTrue(leftovers.isEmpty, "left over: \(leftovers)")
        // Event stream is well-formed.
        XCTAssertTrue(recorder.events.contains { if case .runFinished = $0 { return true }; return false })
        XCTAssertTrue(recorder.events.contains { if case .progress = $0 { return true }; return false })
    }

    func testLoopRunsUntilStoppedByUser() throws {
        var config = smallConfiguration(directory: dir, stages: [.fillVerify, .flushLatency])
        config.loopMode = .untilFailureOrStopped
        var runnerRef: TestRunner?
        let runner = TestRunner(configuration: config) { event in
            if case .passFinished(let p) = event, p.pass == 3 { runnerRef?.cancel() }
        }
        runnerRef = runner
        let report = runner.run()
        XCTAssertEqual(report.passesCompleted, 3)
        XCTAssertEqual(report.passesFailed, 0)
        XCTAssertTrue(report.stoppedByUser)
        XCTAssertEqual(report.verdict, .passed)
        // Every pass uses fresh data.
        XCTAssertEqual(Set(report.passes.map(\.pass)), [1, 2, 3])
    }

    func testLoopStopsAtFirstFailure() throws {
        var config = smallConfiguration(directory: dir, stages: [.fillVerify])
        config.loopMode = .untilFailureOrStopped
        let hooks = FaultHooks()
        let passCounter = Locked(0)
        // Corrupt one bit, but only during the second pass.
        hooks.afterRead = { path, buffer, n, offset in
            guard path.hasSuffix("fill-00001.odt"), offset == 1 << 20, n > 200, passCounter.get() == 2 else { return }
            buffer.storeBytes(of: buffer.load(fromByteOffset: 100, as: UInt8.self) ^ 0x01, toByteOffset: 100, as: UInt8.self)
        }
        let runner = TestRunner(configuration: config, io: FaultyFactory(hooks: hooks)) { event in
            if case .passStarted(let p) = event { passCounter.set(p) }
        }
        let report = runner.run()
        XCTAssertEqual(report.verdict, .failed)
        XCTAssertEqual(report.passes.count, 2, "loop must end at the failing pass")
        XCTAssertEqual(report.passesFailed, 1)
        let stage = try XCTUnwrap(report.passes.last?.stages.first)
        XCTAssertEqual(stage.mismatchCounts[MismatchKind.bitFlips.rawValue], 1)
        let issue = try XCTUnwrap(report.issues.first { $0.category == .dataMismatch })
        XCTAssertEqual(issue.offset, (4 << 20) + (1 << 20)) // file 1 starts at logical 4 MiB
    }

    func testPassesModeRunsExactCount() {
        var config = smallConfiguration(directory: dir, stages: [.flushLatency])
        config.loopMode = .passes(4)
        let report = TestRunner(configuration: config) { _ in }.run()
        XCTAssertEqual(report.passesCompleted, 4)
        XCTAssertEqual(report.verdict, .passed)
    }

    func testFakeCapacityIsDetectedAsAliasing() throws {
        // A counterfeit device: anything written beyond 2 MiB of a file wraps around to the start.
        let config = smallConfiguration(directory: dir, stages: [.fillVerify])
        let hooks = FaultHooks()
        hooks.mapOffset = { path, offset in path.hasSuffix(".odt") ? offset % (2 << 20) : offset }
        let report = TestRunner(configuration: config, io: FaultyFactory(hooks: hooks)) { _ in }.run()
        XCTAssertEqual(report.verdict, .failed)
        let fill = try XCTUnwrap(report.passes.first?.stages.first)
        XCTAssertGreaterThan(fill.mismatchCounts[MismatchKind.misplacedData.rawValue] ?? 0, 0)
        XCTAssertTrue(fill.notes.contains { $0.contains("aliasing") })
    }

    func testLostWritesAreDetectedByRandomIO() throws {
        var config = smallConfiguration(directory: dir, stages: [.randomIO])
        config.randomIO.readPercent = 50
        let hooks = FaultHooks()
        let counter = Locked(0)
        // Silently drop every 10th small (random-phase) write.
        hooks.dropWrite = { _, _, count in
            guard count == 4096 else { return false }
            return counter.mutate { c -> Bool in
                c += 1
                return c % 10 == 0
            }
        }
        let report = TestRunner(configuration: config, io: FaultyFactory(hooks: hooks)) { _ in }.run()
        XCTAssertEqual(report.verdict, .failed)
        let stage = try XCTUnwrap(report.passes.first?.stages.first)
        let stale = (stage.mismatchCounts[MismatchKind.staleData.rawValue] ?? 0)
        XCTAssertGreaterThan(stale, 0, "lost writes should be reported as stale data: \(stage.mismatchCounts)")
    }

    func testReadErrorsAreReported() throws {
        let config = smallConfiguration(directory: dir, stages: [.fillVerify])
        let hooks = FaultHooks()
        hooks.failRead = { path, offset, _ in path.hasSuffix("fill-00002.odt") && offset == 0 }
        let report = TestRunner(configuration: config, io: FaultyFactory(hooks: hooks)) { _ in }.run()
        XCTAssertEqual(report.verdict, .failed)
        XCTAssertTrue(report.issues.contains { $0.category == .readError })
    }

    func testStopDuringFirstPassIsCancelled() {
        var config = smallConfiguration(directory: dir, stages: [.randomIO])
        config.randomIO.maxOperations = nil
        config.randomIO.durationSeconds = 60
        var runnerRef: TestRunner?
        let runner = TestRunner(configuration: config) { event in
            if case .progress(let p) = event, p.phase == "Random I/O" { runnerRef?.cancel() }
        }
        runnerRef = runner
        let start = Date()
        let report = runner.run()
        XCTAssertLessThan(Date().timeIntervalSince(start), 30, "stop must be prompt")
        XCTAssertEqual(report.verdict, .cancelled)
        XCTAssertEqual(report.passesCompleted, 0)
    }

    func testInvalidConfigurationIsRejected() {
        var config = smallConfiguration(directory: dir, stages: [.surfaceWrite])
        config.rawDevicePath = "/dev/null"
        let report = TestRunner(configuration: config) { _ in }.run()
        XCTAssertEqual(report.verdict, .error)
        XCTAssertTrue(report.verdictReasons.contains { $0.contains("not confirmed") })

        config.stages = []
        XCTAssertFalse(config.validationErrors().isEmpty)
    }

    func testDestructiveConfirmationMatchesDeviceName() {
        var config = TestConfiguration(driveID: "disk9", driveName: "X", testDirectory: nil, rawDevicePath: "/dev/rdisk9", stages: [.surfaceWrite])
        config.destructiveConfirmation = "disk8"
        XCTAssertTrue(config.validationErrors().contains { $0.contains("not confirmed") })
        config.destructiveConfirmation = "disk9"
        XCTAssertTrue(config.validationErrors().isEmpty, "\(config.validationErrors())")
    }

    func testSurfaceReadFindsBadSectorLBA() throws {
        // Use a regular file as the "device" (512-byte blocks).
        let path = (dir as NSString).appendingPathComponent("device.img")
        let size = 8 << 20
        FileManager.default.createFile(atPath: path, contents: Data(count: size))
        var config = smallConfiguration(directory: dir, stages: [.surfaceRead])
        config.rawDevicePath = path
        config.surface.chunkBytes = 1 << 20
        let badOffset: UInt64 = (3 << 20) + 512 * 5
        let hooks = FaultHooks()
        hooks.failRead = { _, offset, count in offset <= badOffset && badOffset < offset + UInt64(count) }
        let recorder = EventRecorder()
        let ctx = makeContext(config, stage: .surfaceRead, io: FaultyFactory(hooks: hooks), scratch: nil, recorder: recorder)
        var result = StageResult(stage: .surfaceRead, pass: 1, status: .passed, startedAt: Date(), durationSeconds: 0)
        try SurfaceReadStage().run(ctx, result: &result)
        XCTAssertEqual(result.badSectors, [badOffset / 512])
        XCTAssertEqual(result.bytesRead, UInt64(size))
        XCTAssertEqual(result.surfaceMap?.filter { $0.status == .error }.count, 1)
        XCTAssertTrue(recorder.issues.contains { $0.message.contains("LBA \(badOffset / 512)") })
    }

    func testSurfaceWriteVerifiesPatternsAndDetectsCorruption() throws {
        let path = (dir as NSString).appendingPathComponent("device.img")
        FileManager.default.createFile(atPath: path, contents: Data(count: 4 << 20))
        var config = smallConfiguration(directory: dir, stages: [.surfaceWrite])
        config.rawDevicePath = path
        config.destructiveConfirmation = "device.img"
        config.surface.writePatterns = SurfacePattern.exhaustiveSequence
        config.surface.chunkBytes = 1 << 20

        // Healthy run.
        var recorder = EventRecorder()
        var ctx = makeContext(config, stage: .surfaceWrite, scratch: nil, recorder: recorder)
        var result = StageResult(stage: .surfaceWrite, pass: 1, status: .passed, startedAt: Date(), durationSeconds: 0)
        try SurfaceWriteStage().run(ctx, result: &result)
        XCTAssertEqual(ctx.errorCount, 0, recorder.issues.map(\.message).joined(separator: "\n"))
        XCTAssertEqual(result.bytesWritten, UInt64(5 * (4 << 20)))

        // A stuck bit at one location.
        let hooks = FaultHooks()
        hooks.afterRead = { _, buffer, n, offset in
            let target: UInt64 = (2 << 20) + 777
            guard offset <= target, target < offset + UInt64(n) else { return }
            let i = Int(target - offset)
            buffer.storeBytes(of: buffer.load(fromByteOffset: i, as: UInt8.self) | 0x04, toByteOffset: i, as: UInt8.self)
        }
        recorder = EventRecorder()
        ctx = makeContext(config, stage: .surfaceWrite, io: FaultyFactory(hooks: hooks), scratch: nil, recorder: recorder)
        result = StageResult(stage: .surfaceWrite, pass: 1, status: .passed, startedAt: Date(), durationSeconds: 0)
        try SurfaceWriteStage().run(ctx, result: &result)
        XCTAssertGreaterThan(ctx.errorCount, 0)
        XCTAssertTrue(recorder.issues.contains { $0.offset == (2 << 20) })
    }

    func testReportsEncodeAndDecode() throws {
        var config = smallConfiguration(directory: dir, stages: [.flushLatency])
        config.loopMode = .passes(2)
        let report = TestRunner(configuration: config) { _ in }.run()
        let data = try ReportFormatter.json(report)
        let decoded = try JSONCoding.decoder().decode(RunReport.self, from: data)
        XCTAssertEqual(decoded.id, report.id)
        XCTAssertEqual(decoded.configuration, report.configuration)
        XCTAssertEqual(decoded.passes.count, 2)
        let text = ReportFormatter.text(report)
        XCTAssertTrue(text.contains("PASSED"))
        XCTAssertTrue(text.contains("Flush"))
    }

    func testEventLogRoundTrip() throws {
        let url = URL(fileURLWithPath: (dir as NSString).appendingPathComponent("events.jsonl"))
        let writer = try EventLogWriter(url: url)
        let reader = EventLogReader(url: url)
        writer.write(.passStarted(pass: 1))
        writer.write(.log(LogEntry(level: .info, message: "hello")))
        var events = reader.readNewEvents()
        XCTAssertEqual(events.count, 2)
        writer.write(.passStarted(pass: 2))
        events = reader.readNewEvents()
        XCTAssertEqual(events.count, 1)
        if case .passStarted(let p) = events[0] { XCTAssertEqual(p, 2) } else { XCTFail("wrong event") }
    }

    func testProfilesProduceValidPlans() {
        let volume = Volume(name: "T", mountPoint: dir, mountedFrom: "/dev/disk9s1", bsdName: "disk9s1", fileSystem: "apfs",
                            totalBytes: 1 << 40, freeBytes: 1 << 39, availableBytes: 1 << 39, isWritable: true, isNetwork: false, isBootVolume: false)
        let drive = Drive(id: "disk9", bsdName: "disk9", name: "USB", kind: .external, bus: .usb, capacityBytes: 1 << 40, volumes: [volume])
        for p in TestProfile.allCases {
            let c = p.configuration(for: drive, volume: volume)
            XCTAssertTrue(c.validationErrors().isEmpty, "\(p): \(c.validationErrors())")
            XCTAssertFalse(c.stages.contains(.surfaceWrite), "profiles must never be destructive")
        }
        XCTAssertEqual(TestProfile.burnIn.configuration(for: drive, volume: volume).loopMode, .untilFailureOrStopped)
        XCTAssertTrue(TestProfile.exhaustive.configuration(for: drive, volume: volume).stages.contains(.surfaceRead))

        let share = Drive(id: "net:/Volumes/s", bsdName: nil, name: "s", kind: .network, bus: .network, capacityBytes: 1 << 40,
                          volumes: [volume])
        let nc = TestProfile.exhaustive.configuration(for: share, volume: volume)
        XCTAssertFalse(nc.stages.contains(.surfaceRead), "network shares have no raw device")
        XCTAssertGreaterThan(nc.slowIOThresholdMs, 1000)
    }
}
