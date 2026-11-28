import AppKit
import Combine
import DriveTesterCore
import Foundation

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var drives: [Drive] = []
    @Published var selectedDriveID: String?
    @Published var detailTab: DetailTab = .overview
    @Published private(set) var diagnostics: [String: DiagnosticsReport] = [:]
    @Published private(set) var loadingDiagnostics: Set<String> = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var history: [RunReport] = []

    private(set) var sessions: [String: TestSession] = [:]
    private var monitor: DriveMonitor?
    private var observers: [NSObjectProtocol] = []

    private init() {
        refresh()
        monitor = DriveMonitor {
            Task { @MainActor in AppModel.shared.refresh() }
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in AppModel.shared.refresh() }
            })
        }
        loadHistory()
    }

    var selectedDrive: Drive? { drives.first { $0.id == selectedDriveID } }

    var runningSessionCount: Int { sessions.values.filter { $0.isActive }.count }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        DispatchQueue.global(qos: .userInitiated).async {
            let found = DriveDiscovery.discoverDrives()
            Task { @MainActor in
                self.apply(found)
                self.isRefreshing = false
            }
        }
    }

    private func apply(_ found: [Drive]) {
        // Keep drives that are under test visible even if their volumes were unmounted.
        var result = found
        for (id, s) in sessions where s.isActive && !found.contains(where: { $0.id == id }) {
            result.append(s.drive)
        }
        drives = result
        for d in found { sessions[d.id]?.updateDrive(d) }
        if selectedDriveID == nil || !drives.contains(where: { $0.id == selectedDriveID }) {
            selectedDriveID = drives.first?.id
        }
        for d in found where diagnostics[d.id] == nil { loadDiagnostics(for: d) }
    }

    func loadDiagnostics(for drive: Drive, force: Bool = false) {
        guard force || diagnostics[drive.id] == nil, !loadingDiagnostics.contains(drive.id) else { return }
        loadingDiagnostics.insert(drive.id)
        DispatchQueue.global(qos: .utility).async {
            let report = SystemDiagnosticsProvider().collect(for: drive)
            Task { @MainActor in
                self.diagnostics[drive.id] = report
                self.loadingDiagnostics.remove(drive.id)
            }
        }
    }

    func updateDiagnostics(_ report: DiagnosticsReport) {
        diagnostics[report.driveID] = report
    }

    func session(for drive: Drive) -> TestSession {
        if let s = sessions[drive.id] { return s }
        let s = TestSession(drive: drive, model: self)
        sessions[drive.id] = s
        return s
    }

    func isTesting(_ driveID: String) -> Bool { sessions[driveID]?.isActive ?? false }

    func stopAll() {
        for s in sessions.values where s.isActive { s.stop() }
    }

    // MARK: History

    private var historyURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("OpenDiskTester/Reports", isDirectory: true)
    }

    func record(_ report: RunReport) {
        history.insert(report, at: 0)
        do {
            try FileManager.default.createDirectory(at: historyURL, withIntermediateDirectories: true)
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd-HHmmss"
            let safeID = report.configuration.driveID.replacingOccurrences(of: "/", with: "_")
            let url = historyURL.appendingPathComponent("\(df.string(from: report.startedAt))-\(safeID).json")
            try ReportFormatter.json(report).write(to: url)
        } catch {
            NSLog("Open Disk Tester: could not save report: \(error)")
        }
    }

    private func loadHistory() {
        let decoder = JSONCoding.decoder()
        guard let files = try? FileManager.default.contentsOfDirectory(at: historyURL, includingPropertiesForKeys: nil) else { return }
        history = files.filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? decoder.decode(RunReport.self, from: $0) } }
            .sorted { $0.startedAt > $1.startedAt }
    }

    func reports(for drive: Drive) -> [RunReport] {
        history.filter { $0.configuration.driveID == drive.id || ($0.drive?.serialNumber != nil && $0.drive?.serialNumber == drive.serialNumber) }
    }

    func deleteReport(_ report: RunReport) {
        history.removeAll { $0.id == report.id }
        if let files = try? FileManager.default.contentsOfDirectory(at: historyURL, includingPropertiesForKeys: nil) {
            let decoder = JSONCoding.decoder()
            for f in files {
                if let r = (try? Data(contentsOf: f)).flatMap({ try? decoder.decode(RunReport.self, from: $0) }), r.id == report.id {
                    try? FileManager.default.removeItem(at: f)
                }
            }
        }
    }
}
