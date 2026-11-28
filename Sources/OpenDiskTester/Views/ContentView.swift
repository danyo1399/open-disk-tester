import DriveTesterCore
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 380)
        } detail: {
            if let drive = model.selectedDrive {
                DriveDetailView(drive: drive, session: model.session(for: drive))
                    .id(drive.id)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "externaldrive.badge.questionmark")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text("No drive selected").font(.title2)
                    Text("Connect a drive or mount a network share. It will appear in the sidebar automatically.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.refresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Rescan drives")
                .disabled(model.isRefreshing)
            }
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        List(selection: $model.selectedDriveID) {
            ForEach(DriveKind.allCases, id: \.self) { kind in
                let group = model.drives.filter { $0.kind == kind }
                if !group.isEmpty {
                    Section(kind.displayName) {
                        ForEach(group) { drive in
                            DriveRow(drive: drive,
                                     grade: model.diagnostics[drive.id]?.grade,
                                     testing: model.isTesting(drive.id))
                                .tag(drive.id)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if model.drives.isEmpty {
                if model.isRefreshing { ProgressView("Scanning…") } else { Text("No drives").foregroundStyle(.secondary) }
            }
        }
    }
}

struct DriveRow: View {
    let drive: Drive
    let grade: HealthGrade?
    let testing: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: drive.symbolName)
                .font(.title2)
                .frame(width: 28)
                .foregroundStyle(drive.kind == .network ? Color.blue : Color.primary)
            VStack(alignment: .leading, spacing: 2) {
                Text(drive.name).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if testing {
                ProgressView().controlSize(.small)
            } else if let g = grade {
                HealthDot(grade: g)
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        var parts = [ByteFormat.decimal(drive.capacityBytes), drive.bus.rawValue]
        if drive.isBootDrive { parts.append("Startup") }
        if let id = drive.bsdName { parts.append(id) }
        return parts.joined(separator: " · ")
    }
}

struct DriveDetailView: View {
    let drive: Drive
    @ObservedObject var session: TestSession
    @EnvironmentObject private var model: AppModel
    private var tab: DetailTab { model.detailTab }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch tab {
                case .overview: OverviewView(drive: drive)
                case .health: HealthView(drive: drive)
                case .test: TestView(session: session)
                case .reports: ReportsView(drive: drive)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear {
            if session.isActive || session.report != nil { model.detailTab = .test }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: drive.symbolName)
                    .font(.system(size: 34))
                    .frame(width: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(drive.name).font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Text(headerDetail).foregroundStyle(.secondary).font(.callout).lineLimit(1).truncationMode(.tail)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                if let d = model.diagnostics[drive.id] {
                    HealthBadge(grade: d.grade).fixedSize()
                } else if model.loadingDiagnostics.contains(drive.id) {
                    ProgressView().controlSize(.small)
                }
            }
            Picker("", selection: $model.detailTab) {
                ForEach(DetailTab.allCases) { t in
                    if t == .test && session.isActive {
                        Label(t.rawValue, systemImage: "waveform.path.ecg").tag(t)
                    } else {
                        Text(t.rawValue).tag(t)
                    }
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 420)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var headerDetail: String {
        var parts = [drive.kind.displayName, drive.bus.rawValue, ByteFormat.decimal(drive.capacityBytes)]
        if let s = drive.serialNumber { parts.append("S/N \(s)") }
        if drive.isBootDrive { parts.append("Startup disk") }
        return parts.joined(separator: " · ")
    }
}

enum DetailTab: String, CaseIterable, Identifiable {
    case overview = "Overview", health = "Health", test = "Test", reports = "Reports"
    var id: String { rawValue }
}
