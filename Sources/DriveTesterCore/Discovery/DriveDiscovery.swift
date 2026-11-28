import Foundation

/// Enumerates drives attached to this computer: internal drives, USB /
/// Thunderbolt / external drives, mounted disk images and mounted network
/// shares (SMB, AFP, NFS, WebDAV).
public enum DriveDiscovery {
    public static func discoverDrives() -> [Drive] {
        #if os(macOS)
        return MacDriveDiscovery().discover()
        #else
        return GenericDriveDiscovery().discover()
        #endif
    }

    /// Volume visibility rules shared by the platform implementations.
    static func isUserVisibleMount(_ m: MountEntry) -> Bool {
        #if os(macOS)
        if m.mountPoint == "/" || m.mountPoint == "/System/Volumes/Data" { return true }
        return m.mountPoint.hasPrefix("/Volumes/") || (m.isNetwork && !m.mountPoint.hasPrefix("/System/"))
        #else
        if MountEntry.virtualFileSystems.contains(m.fileSystem) { return false }
        if m.mountPoint.hasPrefix("/proc") || m.mountPoint.hasPrefix("/sys") || m.mountPoint.hasPrefix("/dev") || m.mountPoint.hasPrefix("/run") { return false }
        if m.fileSystem == "squashfs" || m.fileSystem == "iso9660" { return m.mountPoint.hasPrefix("/media") || m.mountPoint.hasPrefix("/mnt") }
        return true
        #endif
    }

    static func makeVolume(_ m: MountEntry, bsd: String?) -> Volume {
        let isBoot = m.isRoot || m.mountPoint == "/System/Volumes/Data"
        var volume = Volume(name: VolumeNaming.displayName(forMountPoint: m.mountPoint), mountPoint: m.mountPoint,
                            mountedFrom: m.mountedFrom, bsdName: bsd, fileSystem: m.fileSystem, totalBytes: m.totalBytes,
                            freeBytes: m.freeBytes, availableBytes: m.availableBytes, isWritable: false,
                            isNetwork: m.isNetwork, isBootVolume: isBoot)
        // Writability is judged where the tests would actually write: boot volumes
        // use the user's temporary directory (the volume roots belong to root).
        volume.isWritable = !m.isReadOnly && FileManager.default.isWritableFile(atPath: volume.defaultTestDirectory)
        return volume
    }

    static func networkDrives(from mounts: [MountEntry]) -> [Drive] {
        mounts.filter { $0.isNetwork && isUserVisibleMount($0) }.map { m in
            let loc = m.networkLocation
            let proto: String
            switch m.fileSystem {
            case "smbfs", "cifs", "smb3": proto = "SMB"
            case "afpfs": proto = "AFP"
            case let t where t.hasPrefix("nfs"): proto = "NFS"
            case "webdav", "davfs": proto = "WebDAV"
            default: proto = m.fileSystem.uppercased()
            }
            let volume = makeVolume(m, bsd: nil)
            let name = loc.share.isEmpty ? volume.name : "\(loc.share) on \(loc.server)"
            return Drive(id: "net:" + m.mountPoint, bsdName: nil, name: name, vendor: nil, model: "\(proto) share",
                         kind: .network, bus: .network, capacityBytes: m.totalBytes, blockSize: 4096,
                         isSolidState: nil, isRemovable: true, isEjectable: true, isWritable: volume.isWritable,
                         volumes: [volume],
                         properties: ["Protocol": proto, "Server": loc.server, "Share": loc.share,
                                      "Mounted From": m.mountedFrom, "File System": m.fileSystem])
        }
    }

    /// Sort: boot drive first, then internal, external, images, network; by name.
    static func sorted(_ drives: [Drive]) -> [Drive] {
        let order: [DriveKind: Int] = [.internal: 0, .external: 1, .diskImage: 2, .network: 3, .other: 4]
        return drives.sorted {
            if $0.isBootDrive != $1.isBootDrive { return $0.isBootDrive }
            if $0.kind != $1.kind { return order[$0.kind, default: 9] < order[$1.kind, default: 9] }
            return $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
    }
}

#if !os(macOS)
/// Linux / generic implementation based on the mount table and /sys/block.
/// Used for development, CI and the command-line tool on non-Mac systems.
struct GenericDriveDiscovery {
    func discover() -> [Drive] {
        let mounts = MountTable.read()
        var drives: [String: Drive] = [:]
        for m in mounts where !m.isNetwork && DriveDiscovery.isUserVisibleMount(m) {
            guard let bsd = m.bsdName else { continue }
            let whole = wholeDisk(of: bsd)
            let volume = DriveDiscovery.makeVolume(m, bsd: bsd)
            if drives[whole] == nil {
                let sys = "/sys/block/\(whole)"
                let removable = (try? String(contentsOfFile: sys + "/removable", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
                let rotational = (try? String(contentsOfFile: sys + "/queue/rotational", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let sectors = UInt64((try? String(contentsOfFile: sys + "/size", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
                let model = (try? String(contentsOfFile: sys + "/device/model", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let bus: BusType = whole.hasPrefix("nvme") ? .nvme : (removable ? .usb : (whole.hasPrefix("loop") ? .virtual : .unknown))
                drives[whole] = Drive(id: whole, bsdName: whole, name: model ?? whole, model: model,
                                      kind: whole.hasPrefix("loop") ? .diskImage : (removable ? .external : .internal),
                                      bus: bus, capacityBytes: sectors * 512, blockSize: 512,
                                      isSolidState: rotational.map { $0 == "0" }, isRemovable: removable)
            }
            drives[whole]!.volumes.append(volume)
            if volume.isBootVolume { drives[whole]!.isBootDrive = true }
        }
        return DriveDiscovery.sorted(Array(drives.values) + DriveDiscovery.networkDrives(from: mounts))
    }

    func wholeDisk(of name: String) -> String {
        if name.hasPrefix("nvme") || name.hasPrefix("mmcblk") || name.hasPrefix("loop") {
            if let r = name.range(of: "p[0-9]+$", options: .regularExpression) { return String(name[..<r.lowerBound]) }
            return name
        }
        if name.hasPrefix("mapper/") || name.hasPrefix("dm-") { return name }
        return name.replacingOccurrences(of: "[0-9]+$", with: "", options: .regularExpression)
    }
}
#endif
