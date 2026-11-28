import AppKit
import DriveTesterCore
import SwiftUI

@main
struct OpenDiskTesterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup("Open Disk Tester") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 1000, minHeight: 680)
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Refresh Drives") { model.refresh() }
                    .keyboardShortcut("r", modifiers: [.command])
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare SwiftPM executable rather than from a bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        SnapshotMode.startIfRequested()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let running = AppModel.shared.runningSessionCount
        guard running > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Stop \(running) running test\(running == 1 ? "" : "s") and quit?"
        alert.informativeText = "Test files are removed when a test stops. Results of the current pass will be lost."
        alert.addButton(withTitle: "Stop Tests and Quit")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        AppModel.shared.stopAll()
        // Give in-process runners a moment to clean up their scratch files.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}
