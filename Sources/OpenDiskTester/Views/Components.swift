import DriveTesterCore
import SwiftUI

extension HealthGrade {
    var color: Color {
        switch self {
        case .good: return .green
        case .caution: return .orange
        case .bad: return .red
        case .unknown: return .gray
        }
    }

    var symbol: String {
        switch self {
        case .good: return "checkmark.seal.fill"
        case .caution: return "exclamationmark.triangle.fill"
        case .bad: return "xmark.octagon.fill"
        case .unknown: return "questionmark.circle"
        }
    }
}

extension IssueSeverity {
    var color: Color {
        switch self {
        case .info: return .secondary
        case .warning: return .orange
        case .error, .fatal: return .red
        }
    }

    var symbol: String {
        switch self {
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.circle.fill"
        case .fatal: return "xmark.octagon.fill"
        }
    }
}

extension StageStatus {
    var color: Color {
        switch self {
        case .passed: return .green
        case .warning: return .orange
        case .failed: return .red
        case .skipped, .cancelled: return .secondary
        }
    }

    var systemImage: String {
        switch self {
        case .passed: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.circle.fill"
        case .skipped: return "minus.circle"
        case .cancelled: return "stop.circle"
        }
    }
}

extension Verdict {
    var color: Color {
        switch self {
        case .passed: return .green
        case .passedWithWarnings: return .orange
        case .failed: return .red
        case .cancelled, .error: return .secondary
        }
    }

    var systemImage: String {
        switch self {
        case .passed: return "checkmark.seal.fill"
        case .passedWithWarnings: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.octagon.fill"
        case .cancelled: return "stop.circle.fill"
        case .error: return "exclamationmark.circle"
        }
    }
}

struct HealthDot: View {
    let grade: HealthGrade
    var body: some View {
        Circle().fill(grade.color).frame(width: 9, height: 9).help("Health: \(grade.rawValue)")
    }
}

struct HealthBadge: View {
    let grade: HealthGrade
    var body: some View {
        Label("Health: \(grade.rawValue)", systemImage: grade.symbol)
            .font(.callout.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(grade.color.opacity(0.15), in: Capsule())
            .foregroundStyle(grade.color)
    }
}

struct SectionBox<Content: View>: View {
    let title: String
    var systemImage: String?
    @ViewBuilder var content: Content

    var body: some View {
        GroupBox {
            content.frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            if let s = systemImage { Label(title, systemImage: s).font(.headline) } else { Text(title).font(.headline) }
        }
    }
}

struct KeyValueGrid: View {
    let items: [KeyValue]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 6) {
            ForEach(items) { kv in
                GridRow {
                    Text(kv.key).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    Text(kv.value).textSelection(.enabled)
                }
            }
        }
    }
}

struct CapacityBar: View {
    let used: UInt64
    let total: UInt64

    var body: some View {
        GeometryReader { geo in
            let f = total > 0 ? CGFloat(Double(used) / Double(total)) : 0
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.2))
                RoundedRectangle(cornerRadius: 4).fill(f > 0.9 ? Color.orange : Color.accentColor)
                    .frame(width: max(2, geo.size.width * min(1, f)))
            }
        }
        .frame(height: 8)
    }
}

struct FindingRow: View {
    let finding: HealthFinding
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: finding.severity.symbol).foregroundStyle(finding.severity.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(finding.title).fontWeight(.medium)
                if !finding.detail.isEmpty { Text(finding.detail).font(.callout).foregroundStyle(.secondary) }
            }
        }
    }
}

/// A grid of coloured cells summarising surface scan results.
struct SurfaceMapView: View {
    let segments: [SurfaceSegment]
    var totalSegments: Int?

    var body: some View {
        let count = max(segments.count, totalSegments ?? 0)
        Canvas { ctx, size in
            guard count > 0 else { return }
            let columns = max(1, Int(sqrt(Double(count) * Double(size.width / max(size.height, 1)))))
            let rows = Int(ceil(Double(count) / Double(columns)))
            let cw = size.width / CGFloat(columns)
            let ch = size.height / CGFloat(max(rows, 1))
            var byIndex: [Int: SurfaceSegment] = [:]
            for s in segments { byIndex[s.index] = s }
            for i in 0..<count {
                let r = CGRect(x: CGFloat(i % columns) * cw, y: CGFloat(i / columns) * ch, width: cw - 1, height: ch - 1)
                let color: Color
                switch byIndex[i]?.status ?? .untested {
                case .untested: color = Color.secondary.opacity(0.15)
                case .ok: color = .green.opacity(0.75)
                case .slow: color = .yellow
                case .verySlow: color = .orange
                case .error: color = .red
                }
                ctx.fill(Path(r), with: .color(color))
            }
        }
        .frame(minHeight: 120)
    }
}

struct SurfaceLegend: View {
    var body: some View {
        HStack(spacing: 14) {
            legend(.green.opacity(0.75), "OK")
            legend(.yellow, "Slow")
            legend(.orange, "Very slow")
            legend(.red, "Unreadable")
            legend(Color.secondary.opacity(0.15), "Not yet scanned")
        }
        .font(.caption)
    }

    private func legend(_ c: Color, _ t: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(c).frame(width: 10, height: 10)
            Text(t).foregroundStyle(.secondary)
        }
    }
}
