import DriveTesterCore
import SwiftUI

struct OverviewView: View {
    let drive: Drive
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SectionBox(title: "Drive", systemImage: "info.circle") {
                    KeyValueGrid(items: driveItems).padding(6)
                }
                SectionBox(title: "Volumes", systemImage: "folder") {
                    if drive.volumes.isEmpty {
                        Text(drive.kind == .network ? "The share is not mounted." :
                            "No mounted volumes. File-level tests need a mounted, writable volume; surface tests can still scan the raw device.")
                            .foregroundStyle(.secondary)
                            .padding(6)
                    } else {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(drive.volumes) { v in
                                VolumeRow(volume: v)
                            }
                        }
                        .padding(6)
                    }
                }
                if let d = model.diagnostics[drive.id] {
                    SectionBox(title: "Health summary", systemImage: d.grade.symbol) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(d.findings.filter { $0.severity >= .warning }.prefix(5)) { FindingRow(finding: $0) }
                            if !d.findings.contains(where: { $0.severity >= .warning }) {
                                Text(d.grade == .unknown ? "No health data is available for this drive. Run a test to verify it." :
                                    "No health problems reported.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(6)
                    }
                }
            }
            .padding(20)
        }
    }

    private var driveItems: [KeyValue] {
        var items: [KeyValue] = [
            KeyValue("Name", drive.name),
            KeyValue("Type", drive.kind.displayName),
            KeyValue("Connection", drive.bus.rawValue),
            KeyValue("Capacity", "\(ByteFormat.decimal(drive.capacityBytes)) (\(ByteFormat.string(drive.capacityBytes)))"),
        ]
        if let b = drive.bsdName { items.append(KeyValue("Device", "/dev/\(b)")) }
        if let m = drive.model { items.append(KeyValue("Model", m)) }
        if let v = drive.vendor { items.append(KeyValue("Vendor", v)) }
        if let s = drive.serialNumber { items.append(KeyValue("Serial Number", s)) }
        if let f = drive.firmwareRevision { items.append(KeyValue("Firmware", f)) }
        if let ss = drive.isSolidState { items.append(KeyValue("Media", ss ? "Solid state" : "Rotational")) }
        if drive.kind != .network { items.append(KeyValue("Block Size", "\(drive.blockSize) bytes")) }
        items.append(KeyValue("Removable / Ejectable", "\(drive.isRemovable ? "Yes" : "No") / \(drive.isEjectable ? "Yes" : "No")"))
        items.append(KeyValue("Startup Disk", drive.isBootDrive ? "Yes" : "No"))
        for (k, v) in drive.properties.sorted(by: { $0.key < $1.key }) where !items.contains(where: { $0.key == k }) {
            items.append(KeyValue(k, v))
        }
        return items
    }
}

struct VolumeRow: View {
    let volume: Volume

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: volume.isNetwork ? "network" : "externaldrive")
                Text(volume.name).fontWeight(.medium)
                Text(volume.mountPoint).foregroundStyle(.secondary).font(.callout)
                Spacer()
                Text(volume.fileSystem.uppercased()).font(.caption).foregroundStyle(.secondary)
                if !volume.isWritable { Text("Read-only").font(.caption).foregroundStyle(.orange) }
            }
            CapacityBar(used: volume.usedBytes, total: volume.totalBytes)
            Text("\(ByteFormat.decimal(volume.availableBytes)) available of \(ByteFormat.decimal(volume.totalBytes))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
