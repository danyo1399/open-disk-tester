import AppKit
import DriveTesterCore
import SwiftUI

struct ReportsView: View {
    let drive: Drive
    @EnvironmentObject private var model: AppModel
    @State private var selection: UUID?

    var body: some View {
        let reports = model.reports(for: drive)
        HSplitView {
            List(selection: $selection) {
                ForEach(reports) { r in
                    HStack(spacing: 8) {
                        Image(systemName: r.verdict.systemImage).foregroundStyle(r.verdict.color)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.startedAt.formatted(date: .abbreviated, time: .shortened))
                            Text("\(r.passesCompleted) passes · \(ByteFormat.duration(r.durationSeconds)) · \(r.configuration.stages.map(\.shortName).joined(separator: ", "))")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .tag(r.id)
                    .contextMenu {
                        Button("Delete Report", role: .destructive) { model.deleteReport(r) }
                    }
                }
            }
            .frame(minWidth: 240, idealWidth: 280, maxWidth: 360)
            .overlay {
                if reports.isEmpty {
                    Text("No reports yet for this drive.").foregroundStyle(.secondary)
                }
            }

            Group {
                if let r = reports.first(where: { $0.id == selection }) ?? reports.first {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(r.verdict.title).font(.headline).foregroundStyle(r.verdict.color)
                            Spacer()
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(ReportFormatter.text(r), forType: .string)
                            }
                            Button("Save…") { save(r) }
                        }
                        .padding(10)
                        Divider()
                        ScrollView([.vertical, .horizontal]) {
                            Text(ReportFormatter.text(r))
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                } else {
                    Text("Select a report").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func save(_ r: RunReport) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText, .json]
        panel.nameFieldStringValue = "DriveTest-\(r.configuration.driveID.replacingOccurrences(of: "/", with: "_")).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if url.pathExtension.lowercased() == "json" {
            try? ReportFormatter.json(r).write(to: url)
        } else {
            try? ReportFormatter.text(r).write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
