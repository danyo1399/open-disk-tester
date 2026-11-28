@testable import DriveTesterCore
import Foundation
import XCTest

/// Drives the real `drivetester helper` process through the same file
/// protocol the app uses for privileged runs (everything after the macOS
/// authorisation prompt). Requires `swift build` to have produced the binary.
final class HelperIntegrationTests: XCTestCase {
    private func helperBinary() throws -> URL {
        var dir = Bundle(for: HelperIntegrationTests.self).bundleURL.deletingLastPathComponent()
        for _ in 0..<4 {
            let candidate = dir.appendingPathComponent("drivetester")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        throw XCTSkip("drivetester binary not built; run `swift build` first")
    }

    private func runHelper(config: TestConfiguration, stopAfterProgress: Bool) throws -> (events: [TestEvent], status: Int32) {
        let binary = try helperBinary()
        let session = try HelperSession.create()
        defer { session.cleanup() }
        try JSONCoding.encoder().encode(config).write(to: session.configURL)

        let process = Process()
        process.executableURL = binary
        process.arguments = ["helper", "--session", session.directory.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()

        let reader = EventLogReader(url: session.eventsURL)
        var events: [TestEvent] = []
        let deadline = Date().addingTimeInterval(120)
        var finished = false
        while !finished && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            session.touchHeartbeat()
            for e in reader.readNewEvents() {
                events.append(e)
                if case .progress = e, stopAfterProgress, !session.stopRequested { session.requestStop() }
                if case .runFinished = e { finished = true }
            }
        }
        process.waitUntilExit()
        XCTAssertTrue(finished, "helper did not report runFinished")
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.reportURL.path), "helper must write report.json")
        return (events, process.terminationStatus)
    }

    func testHelperStreamsEventsAndCompletes() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var config = smallConfiguration(directory: dir, stages: [.fillVerify, .flushLatency])
        config.loopMode = .passes(2)
        let (events, status) = try runHelper(config: config, stopAfterProgress: false)
        XCTAssertEqual(status, 0)
        guard case .runFinished(let report)? = events.last else { return XCTFail("last event must be runFinished") }
        XCTAssertEqual(report.verdict, .passed)
        XCTAssertEqual(report.passesCompleted, 2)
        XCTAssertTrue(events.contains { if case .stageFinished = $0 { return true }; return false })
    }

    func testHelperHonoursStopRequest() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var config = smallConfiguration(directory: dir, stages: [.randomIO])
        config.randomIO.maxOperations = nil
        config.randomIO.durationSeconds = 600
        config.loopMode = .untilFailureOrStopped
        let start = Date()
        let (events, status) = try runHelper(config: config, stopAfterProgress: true)
        XCTAssertLessThan(Date().timeIntervalSince(start), 60)
        XCTAssertEqual(status, 3, "stopped before a full pass")
        guard case .runFinished(let report)? = events.last else { return XCTFail("missing runFinished") }
        XCTAssertEqual(report.verdict, .cancelled)
        XCTAssertTrue(report.stoppedByUser)
        // The scratch directory is cleaned up after a stop.
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        XCTAssertTrue(leftovers.filter { $0.hasPrefix(AppInfo.scratchPrefix) }.isEmpty)
    }
}
