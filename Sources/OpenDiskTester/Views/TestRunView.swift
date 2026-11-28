import AppKit
import Charts
import DriveTesterCore
import SwiftUI
import UniformTypeIdentifiers

struct TestRunView: View {
    @ObservedObject var session: TestSession

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                statusHeader
                if let p = session.progress, session.isActive {
                    progressSection(p)
                }
                stagesSection
                if !session.samples.isEmpty { throughputSection }
                if !session.surface.isEmpty {
                    SectionBox(title: "Surface map", systemImage: "square.grid.3x3.fill") {
                        VStack(alignment: .leading, spacing: 8) {
                            SurfaceMapView(segments: session.surface, totalSegments: session.surface.count)
                                .frame(height: 160)
                            SurfaceLegend()
                        }
                        .padding(6)
                    }
                }
                if !session.issues.isEmpty { issuesSection }
                logSection
            }
            .padding(20)
        }
    }

    // MARK: Header

    private var statusHeader: some View {
        HStack(alignment: .center, spacing: 14) {
            if let r = session.report {
                Image(systemName: r.verdict.systemImage).font(.system(size: 36)).foregroundStyle(r.verdict.color)
                VStack(alignment: .leading, spacing: 3) {
                    Text(r.verdict.title).font(.title2.weight(.semibold)).foregroundStyle(r.verdict.color)
                    Text(r.verdictReasons.joined(separator: " ")).foregroundStyle(.secondary).font(.callout)
                    Text("\(r.passesCompleted) passes completed in \(ByteFormat.duration(r.durationSeconds))")
                        .foregroundStyle(.secondary).font(.callout)
                }
            } else {
                ProgressView().controlSize(.regular)
                VStack(alignment: .leading, spacing: 3) {
                    Text(headline).font(.title2.weight(.semibold))
                    HStack(spacing: 12) {
                        Text(session.configuration.loopMode.description)
                        if let s = session.startedAt {
                            Text("Elapsed ") + Text(s, style: .timer)
                        }
                        if session.errorCount > 0 { Text("\(session.errorCount) errors").foregroundStyle(.red) }
                        if session.warningCount > 0 { Text("\(session.warningCount) warnings").foregroundStyle(.orange) }
                    }
                    .foregroundStyle(.secondary).font(.callout)
                }
            }
            Spacer()
            if session.isActive {
                Button(role: .destructive) {
                    session.stop()
                } label: {
                    Label(session.state == .stopping ? "Stopping…" : "Stop", systemImage: "stop.fill")
                }
                .controlSize(.large)
                .disabled(session.state == .stopping)
            } else {
                Menu {
                    Button("Save Text Report…") { export(text: true) }
                    Button("Save JSON Report…") { export(text: false) }
                    Button("Copy Report") {
                        if let r = session.report {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(ReportFormatter.text(r), forType: .string)
                        }
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .fixedSize()
                .disabled(session.report == nil)
                Button {
                    session.reset()
                } label: {
                    Label("New Test", systemImage: "arrow.counterclockwise")
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var headline: String {
        switch session.state {
        case .starting: return "Starting…"
        case .stopping: return "Stopping – cleaning up test files…"
        default:
            if let s = session.currentStage { return "Pass \(max(session.currentPass, 1)) · \(s.displayName)" }
            return "Running…"
        }
    }

    private func progressSection(_ p: StageProgress) -> some View {
        SectionBox(title: "Progress", systemImage: "gauge.with.dots.needle.33percent") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("\(p.stage.shortName) – \(p.phase)")
                    Spacer()
                    Text(String(format: "%.1f%%", p.fraction * 100)).monospacedDigit()
                }
                ProgressView(value: p.fraction)
                HStack {
                    Text("Pass \(p.pass) overall")
                    Spacer()
                    Text(String(format: "%.0f%%", p.passFraction * 100)).monospacedDigit()
                }
                .font(.caption).foregroundStyle(.secondary)
                ProgressView(value: p.passFraction).tint(.secondary)
                HStack(spacing: 18) {
                    if p.bytesPerSecond > 0 { Label(ByteFormat.rate(p.bytesPerSecond), systemImage: "speedometer") }
                    if p.bytesTotal > 0 { Label("\(ByteFormat.string(p.bytesDone)) of \(ByteFormat.string(p.bytesTotal))", systemImage: "internaldrive") }
                    if let eta = p.etaSeconds { Label("ETA \(ByteFormat.duration(eta))", systemImage: "clock") }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    // MARK: Stages

    private var stagesSection: some View {
        SectionBox(title: session.passes.isEmpty ? "Tests" : "Tests – pass \(max(session.currentPass, 1)) (\(session.passes.count) completed)", systemImage: "checklist") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(session.configuration.stages) { stage in
                    StageResultRow(stage: stage,
                                   status: session.stageStatus[stage],
                                   isCurrent: session.isActive && session.currentStage == stage,
                                   result: session.lastStageResults[stage])
                }
                if session.passes.count > 1 || (session.passes.count == 1 && session.configuration.loopMode != .once) {
                    Divider()
                    PassHistoryStrip(passes: session.passes)
                }
            }
            .padding(6)
        }
    }

    private var throughputSection: some View {
        SectionBox(title: "Throughput – \(session.currentStage?.shortName ?? "")", systemImage: "chart.xyaxis.line") {
            Chart(Array(session.samples.enumerated()), id: \.offset) { item in
                LineMark(x: .value("Position", item.element.position * 100),
                         y: .value("MB/s", item.element.bytesPerSecond / 1_000_000))
                    .foregroundStyle(by: .value("Phase", item.element.phase))
                    .interpolationMethod(.monotone)
            }
            .chartXAxisLabel("Progress through phase (%)")
            .chartYAxisLabel("MB/s")
            .chartXScale(domain: 0...100)
            .frame(height: 200)
            .padding(6)
        }
    }

    // MARK: Issues & log

    private var issuesSection: some View {
        SectionBox(title: "Issues (\(session.issues.count))", systemImage: "exclamationmark.bubble") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(session.issues.suffix(200).reversed()) { issue in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: issue.severity.symbol).foregroundStyle(issue.severity.color)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(issue.message).textSelection(.enabled)
                            Text("Pass \(issue.pass)\(issue.stage.map { " · \($0.shortName)" } ?? "") · \(issue.date.formatted(date: .omitted, time: .standard))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    private var logSection: some View {
        DisclosureGroup("Log (\(session.log.count) entries)") {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(session.log.suffix(500)) { e in
                        Text("\(e.date.formatted(date: .omitted, time: .standard))  \(e.message)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(e.level == .error ? Color.red : (e.level == .warning ? Color.orange : Color.primary))
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 220)
        }
    }

    private func export(text: Bool) {
        guard let r = session.report else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [text ? .plainText : .json]
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd-HHmm"
        panel.nameFieldStringValue = "DriveTest-\(r.configuration.driveID.replacingOccurrences(of: "/", with: "_"))-\(df.string(from: r.startedAt)).\(text ? "txt" : "json")"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if text {
                try ReportFormatter.text(r).write(to: url, atomically: true, encoding: .utf8)
            } else {
                try ReportFormatter.json(r).write(to: url)
            }
        } catch {
            session.errorMessage = "Could not save the report: \(error.localizedDescription)"
        }
    }
}

struct StageResultRow: View {
    let stage: StageKind
    let status: StageStatus?
    let isCurrent: Bool
    let result: StageResult?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Group {
                    if isCurrent {
                        ProgressView().controlSize(.small)
                    } else if let s = status {
                        Image(systemName: s.systemImage).foregroundStyle(s.color)
                    } else {
                        Image(systemName: "circle").foregroundStyle(.tertiary)
                    }
                }
                .frame(width: 18)
                Text(stage.displayName).fontWeight(isCurrent ? .semibold : .regular)
                Spacer()
                if let r = result {
                    Text(ByteFormat.duration(r.durationSeconds)).foregroundStyle(.secondary).font(.caption).monospacedDigit()
                }
            }
            if let r = result, !r.metrics.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), alignment: .leading)], alignment: .leading, spacing: 2) {
                    ForEach(r.metrics.prefix(8)) { m in
                        Text("\(m.name): ").foregroundColor(.secondary) + Text(m.value)
                    }
                }
                .font(.caption)
                .padding(.leading, 26)
                ForEach(r.notes, id: \.self) { n in
                    Text(n).font(.caption).foregroundStyle(.orange).padding(.leading, 26)
                }
            }
        }
    }
}

struct PassHistoryStrip: View {
    let passes: [PassResult]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Pass history").font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                HStack(spacing: 3) {
                    ForEach(passes) { p in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(p.status.color)
                            .frame(width: 14, height: 22)
                            .help("Pass \(p.pass): \(p.status.rawValue), \(ByteFormat.duration(p.durationSeconds))")
                    }
                }
            }
        }
    }
}
