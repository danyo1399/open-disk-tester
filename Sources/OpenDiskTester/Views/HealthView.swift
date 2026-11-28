import DriveTesterCore
import SwiftUI

struct HealthView: View {
    let drive: Drive
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    if let d = model.diagnostics[drive.id] {
                        HealthBadge(grade: d.grade)
                        Text("SMART: \(d.smartStatus.rawValue)\(d.smartSource.map { " · \($0)" } ?? "")")
                            .foregroundStyle(.secondary)
                        Text("Updated \(d.collectedAt.formatted(date: .omitted, time: .standard))")
                            .foregroundStyle(.tertiary)
                            .font(.caption)
                    }
                    Spacer()
                    if model.loadingDiagnostics.contains(drive.id) { ProgressView().controlSize(.small) }
                    Button {
                        model.loadDiagnostics(for: drive, force: true)
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.loadingDiagnostics.contains(drive.id))
                }
                if let d = model.diagnostics[drive.id] {
                    content(d)
                } else {
                    ProgressView("Reading diagnostics…").frame(maxWidth: .infinity).padding(40)
                }
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private func content(_ d: DiagnosticsReport) -> some View {
        SectionBox(title: "Assessment", systemImage: "stethoscope") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(d.findings) { FindingRow(finding: $0) }
                if d.findings.isEmpty { Text("No findings.").foregroundStyle(.secondary) }
            }
            .padding(6)
        }

        if let n = d.nvme {
            SectionBox(title: "NVMe Health Log", systemImage: "memorychip") {
                KeyValueGrid(items: nvmeItems(n)).padding(6)
            }
        }

        if !d.ataAttributes.isEmpty {
            SectionBox(title: "SMART Attributes", systemImage: "list.bullet.rectangle") {
                Table(d.ataAttributes) {
                    TableColumn("ID") { a in Text("\(a.id)").monospacedDigit() }.width(40)
                    TableColumn("Attribute") { a in
                        Text(a.name).foregroundStyle(a.isFailingNow ? Color.red : (ATASMARTParser.criticalIDs.contains(a.id) && (a.raw & 0xFFFF_FFFF) > 0 ? Color.orange : Color.primary))
                    }
                    TableColumn("Value") { a in Text("\(a.current)").monospacedDigit() }.width(50)
                    TableColumn("Worst") { a in Text("\(a.worst)").monospacedDigit() }.width(50)
                    TableColumn("Threshold") { a in Text(a.threshold.map(String.init) ?? "–").monospacedDigit() }.width(70)
                    TableColumn("Raw") { a in Text(a.displayRaw).monospacedDigit() }
                    TableColumn("Type") { a in Text(a.isPrefailure ? "Pre-fail" : "Old age").foregroundStyle(.secondary) }.width(70)
                }
                .frame(minHeight: CGFloat(min(d.ataAttributes.count, 18) * 24 + 30))
            }
        }

        if let s = d.ioStatistics {
            SectionBox(title: "I/O Statistics (since connected / boot)", systemImage: "chart.bar") {
                KeyValueGrid(items: [
                    KeyValue("Data read", ByteFormat.decimal(s.bytesRead)),
                    KeyValue("Data written", ByteFormat.decimal(s.bytesWritten)),
                    KeyValue("Read / write operations", "\(s.readOperations) / \(s.writeOperations)"),
                    KeyValue("Read errors", "\(s.readErrors)"),
                    KeyValue("Write errors", "\(s.writeErrors)"),
                    KeyValue("Read retries", "\(s.readRetries)"),
                    KeyValue("Write retries", "\(s.writeRetries)"),
                    KeyValue("Average read latency", s.averageReadLatencyNanos.map { ByteFormat.latency($0) } ?? "–"),
                    KeyValue("Average write latency", s.averageWriteLatencyNanos.map { ByteFormat.latency($0) } ?? "–"),
                ]).padding(6)
            }
        }

        if let net = d.network {
            SectionBox(title: "Network Share", systemImage: "network") {
                VStack(alignment: .leading, spacing: 8) {
                    KeyValueGrid(items: [KeyValue("Protocol", net.protocolName), KeyValue("Server", net.server), KeyValue("Share", net.share)] + net.attributes)
                    if let l = net.probeLatency { Text("Metadata round-trip: \(l.oneLine)").font(.callout).foregroundStyle(.secondary) }
                }
                .padding(6)
            }
        }

        if !d.properties.isEmpty {
            SectionBox(title: "Device Details", systemImage: "info.circle") {
                KeyValueGrid(items: d.properties).padding(6)
            }
        }

        if !d.notes.isEmpty {
            SectionBox(title: "Notes", systemImage: "text.bubble") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(d.notes, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
                }
                .padding(6)
            }
        }
    }

    private func nvmeItems(_ n: NVMeHealthLog) -> [KeyValue] {
        var items = [
            KeyValue("Critical warning", n.criticalWarning == 0 ? "None" : n.criticalWarningDescriptions.joined(separator: "; ")),
            KeyValue("Temperature", "\(n.temperatureCelsius) °C"),
            KeyValue("Available spare", "\(n.availableSparePercent)% (threshold \(n.availableSpareThresholdPercent)%)"),
            KeyValue("Percentage used", "\(n.percentageUsed)%"),
            KeyValue("Data read", ByteFormat.decimal(UInt64(min(n.bytesRead, 1.8e19)))),
            KeyValue("Data written", ByteFormat.decimal(UInt64(min(n.bytesWritten, 1.8e19)))),
            KeyValue("Host read / write commands", "\(n.hostReadCommands) / \(n.hostWriteCommands)"),
            KeyValue("Controller busy time", "\(n.controllerBusyMinutes) min"),
            KeyValue("Power cycles", "\(n.powerCycles)"),
            KeyValue("Power-on hours", "\(n.powerOnHours)"),
            KeyValue("Unsafe shutdowns", "\(n.unsafeShutdowns)"),
            KeyValue("Media and data integrity errors", "\(n.mediaErrors)"),
            KeyValue("Error log entries", "\(n.errorLogEntries)"),
            KeyValue("Warning / critical temperature time", "\(n.warningTemperatureMinutes) / \(n.criticalTemperatureMinutes) min"),
        ]
        if !n.temperatureSensorsKelvin.isEmpty {
            items.append(KeyValue("Temperature sensors", n.temperatureSensorsKelvin.map { "\($0 - 273) °C" }.joined(separator: ", ")))
        }
        return items
    }
}
