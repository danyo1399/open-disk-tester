import AppKit
import DriveTesterCore
import SwiftUI

/// `OpenDiskTester --snapshot <dir>`: renders every tab of the UI to PNG files
/// and runs a short real test through the in-app engine, capturing it while
/// running and when finished. Used by CI to verify the GUI end-to-end on a Mac
/// without anyone at the keyboard; exits with 0 when the test passed.
@MainActor
enum SnapshotMode {
    static var outputDirectory: URL?

    static func startIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return }
        let dir = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        outputDirectory = dir
        // Safety net: never hang a CI job.
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) {
            print("snapshot: timed out")
            exit(2)
        }
        Task { @MainActor in await run(dir) }
    }

    private static func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    private static func run(_ dir: URL) async {
        let model = AppModel.shared
        for _ in 0..<100 where model.drives.isEmpty { await sleep(0.2) }
        print("snapshot: drives = \(model.drives.map { "\($0.id) [\($0.kind.rawValue)]" }.joined(separator: ", "))")
        guard let drive = model.drives.first(where: { $0.isBootDrive }) ?? model.drives.first(where: { !$0.writableVolumes.isEmpty }) else {
            print("snapshot: no drive found")
            exit(1)
        }
        model.selectedDriveID = drive.id
        model.loadDiagnostics(for: drive, force: true)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "Open Disk Tester"
        window.contentView = NSHostingView(rootView: ContentView().environmentObject(model))
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<50 where model.loadingDiagnostics.contains(drive.id) { await sleep(0.2) }
        await sleep(1.5)

        for tab in DetailTab.allCases {
            model.detailTab = tab
            await sleep(1.2)
            capture(window, name: "1-\(tab.rawValue.lowercased())")
        }

        // Run a short real test (2 passes) through the GUI's session object.
        let session = model.session(for: drive)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("odt-snapshot-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        session.customFolder = scratch.path
        session.profile = .quick
        session.configuration.fill.maxBytes = 768 << 20
        session.configuration.randomIO.durationSeconds = 6
        session.configuration.randomIO.fileBytes = 128 << 20
        session.loopChoice = .passes
        session.loopPasses = 2
        model.detailTab = .test
        await sleep(0.8)
        capture(window, name: "2-test-setup")
        session.start()
        if let e = session.errorMessage {
            print("snapshot: could not start test: \(e)")
            exit(1)
        }
        await sleep(2.5)
        capture(window, name: "3-test-running")
        var waited = 0.0
        while session.isActive && waited < 480 {
            await sleep(0.5)
            waited += 0.5
            if Int(waited * 2) % 20 == 0, let p = session.progress {
                print("snapshot: pass \(p.pass) \(p.stage.shortName) \(p.phase) \(Int(p.fraction * 100))%")
            }
        }
        await sleep(1.5)
        capture(window, name: "4-test-finished")
        try? FileManager.default.removeItem(at: scratch)

        guard let report = session.report else {
            print("snapshot: test did not finish")
            exit(1)
        }
        let text = ReportFormatter.text(report)
        try? text.write(to: dir.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        print(text)
        let ok = report.verdict == .passed || report.verdict == .passedWithWarnings
        print("snapshot: verdict \(report.verdict.rawValue), \(report.passesCompleted) passes")
        exit(ok && report.passesCompleted == 2 ? 0 : 1)
    }

    private static func capture(_ window: NSWindow, name: String) {
        guard let dir = outputDirectory, let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        let url = dir.appendingPathComponent("\(name).png")
        try? png.write(to: url)
        print("snapshot: wrote \(url.lastPathComponent)")
    }
}
