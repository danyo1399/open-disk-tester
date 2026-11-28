import Foundation

/// Parsing helpers shared by the CLI and the app.
public enum ValueParser {
    /// Parses sizes like "512M", "10G", "1.5T", "4096" (bytes). Binary units.
    public static func bytes(_ text: String) -> UInt64? {
        let t = text.trimmingCharacters(in: .whitespaces).uppercased()
        guard !t.isEmpty else { return nil }
        let k = 1024.0, m = k * 1024, g = m * 1024, tb = g * 1024
        let units: [(String, Double)] = [("TIB", tb), ("GIB", g), ("MIB", m), ("KIB", k),
                                         ("TB", tb), ("GB", g), ("MB", m), ("KB", k),
                                         ("T", tb), ("G", g), ("M", m), ("K", k), ("B", 1)]
        for (suffix, mult) in units where t.hasSuffix(suffix) {
            guard let v = Double(t.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)), v >= 0 else { return nil }
            return UInt64(v * mult)
        }
        return UInt64(t)
    }

    /// Parses durations like "90", "90s", "30m", "2h", "1d", "1h30m".
    public static func seconds(_ text: String) -> TimeInterval? {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        if let v = Double(t) { return v }
        var total: Double = 0
        var number = ""
        var any = false
        for ch in t {
            if ch.isNumber || ch == "." {
                number.append(ch)
                continue
            }
            guard let v = Double(number) else { return nil }
            switch ch {
            case "s": total += v
            case "m": total += v * 60
            case "h": total += v * 3600
            case "d": total += v * 86400
            default: return nil
            }
            number = ""
            any = true
        }
        if !number.isEmpty { return nil }
        return any ? total : nil
    }

    public static func stage(_ name: String) -> StageKind? {
        switch name.lowercased().replacingOccurrences(of: "_", with: "-") {
        case "fill", "fill-verify", "fillverify", "capacity": return .fillVerify
        case "random", "random-io", "randomio", "iops": return .randomIO
        case "metadata", "meta", "files": return .metadataStress
        case "flush", "sync", "fsync": return .flushLatency
        case "surface", "surface-read", "read-scan", "scan": return .surfaceRead
        case "surface-write", "write-scan", "destructive", "erase": return .surfaceWrite
        default: return StageKind(rawValue: name)
        }
    }

    public static func profile(_ name: String) -> TestProfile? {
        switch name.lowercased() {
        case "quick", "q": return .quick
        case "standard", "std", "normal": return .standard
        case "exhaustive", "full", "thorough": return .exhaustive
        case "burn-in", "burnin", "burn", "loop": return .burnIn
        default: return nil
        }
    }
}

/// Finds the drive (and optional test directory) referred to by a user argument:
/// a drive id / BSD name ("disk4"), a device path ("/dev/disk4"), a mount
/// point or any directory on a volume.
public enum DriveResolver {
    public struct Resolution {
        public var drive: Drive
        public var volume: Volume?
        public var testDirectory: String?
    }

    public static func resolve(_ argument: String, in drives: [Drive]) -> Resolution? {
        var arg = argument
        if arg.hasPrefix("/dev/r") { arg = "/dev/" + arg.dropFirst(6) }
        if arg.hasPrefix("/dev/") { arg = String(arg.dropFirst(5)) }
        if let d = drives.first(where: { $0.id == arg || $0.bsdName == arg }) {
            return Resolution(drive: d, volume: d.writableVolumes.first ?? d.volumes.first, testDirectory: nil)
        }
        // Partition / APFS volume BSD name.
        for d in drives {
            if let v = d.volumes.first(where: { $0.bsdName == arg }) { return Resolution(drive: d, volume: v, testDirectory: nil) }
        }
        // A path on a volume.
        var isDir: ObjCBool = false
        let path = (argument as NSString).standardizingPath
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
        let resolved = (path as NSString).resolvingSymlinksInPath
        var best: (Drive, Volume)?
        for d in drives {
            for v in d.volumes {
                let mp = v.mountPoint
                let matches = resolved == mp || resolved.hasPrefix(mp == "/" ? "/" : mp + "/")
                if matches && (best == nil || mp.count > best!.1.mountPoint.count) { best = (d, v) }
            }
        }
        guard let (d, v) = best else { return folderResolution(path) }
        let isMountPoint = resolved == v.mountPoint
        return Resolution(drive: d, volume: v, testDirectory: isMountPoint ? nil : path)
    }

    /// Any folder can be tested even when its file system is not backed by a
    /// recognised drive (FUSE, overlay, container file systems, …).
    static func folderResolution(_ path: String) -> Resolution? {
        guard let m = MountTable.entry(containing: path) else { return nil }
        let volume = DriveDiscovery.makeVolume(m, bsd: m.bsdName)
        let drive = Drive(id: "path:" + m.mountPoint, bsdName: nil, name: "\(volume.name) (\(m.fileSystem))",
                          kind: m.isNetwork ? .network : .other, bus: m.isNetwork ? .network : .unknown,
                          capacityBytes: m.totalBytes, blockSize: 512,
                          isWritable: volume.isWritable, volumes: [volume],
                          properties: ["Mounted From": m.mountedFrom, "File System": m.fileSystem])
        return Resolution(drive: drive, volume: volume, testDirectory: path)
    }
}
