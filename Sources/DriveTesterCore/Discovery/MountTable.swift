import CDriveKit
import Foundation

public struct MountEntry: Sendable, Equatable {
    public var mountPoint: String
    public var mountedFrom: String
    public var fileSystem: String
    public var totalBytes: UInt64
    public var freeBytes: UInt64
    public var availableBytes: UInt64
    public var isLocal: Bool
    public var isReadOnly: Bool
    public var isRoot: Bool

    /// BSD device name for local mounts ("disk3s1s1"), nil for network / virtual mounts.
    public var bsdName: String? {
        guard mountedFrom.hasPrefix("/dev/") else { return nil }
        return String(mountedFrom.dropFirst(5))
    }

    public static let networkFileSystems: Set<String> = [
        "smbfs", "afpfs", "nfs", "nfs4", "webdav", "cifs", "smb3", "ftp", "fuse.sshfs", "macfuse_sshfs", "davfs", "9p",
    ]

    public var isNetwork: Bool {
        if MountEntry.networkFileSystems.contains(fileSystem) { return true }
        if fileSystem.hasPrefix("nfs") || fileSystem.contains("sshfs") { return true }
        return !isLocal && !MountEntry.virtualFileSystems.contains(fileSystem)
    }

    static let virtualFileSystems: Set<String> = [
        "autofs", "devfs", "proc", "sysfs", "tmpfs", "devtmpfs", "cgroup", "cgroup2", "overlay", "mqueue", "debugfs",
        "securityfs", "pstore", "bpf", "tracefs", "configfs", "fusectl", "hugetlbfs", "binfmt_misc", "nsfs", "ramfs",
        "nullfs", "lifs",
    ]

    /// Splits a network mount source into server and share.
    public var networkLocation: (server: String, share: String) {
        var s = mountedFrom
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        while s.hasPrefix("/") { s.removeFirst() }
        if let at = s.lastIndex(of: "@") { s = String(s[s.index(after: at)...]) }
        if fileSystem.hasPrefix("nfs"), let colon = s.firstIndex(of: ":") {
            return (String(s[..<colon]), String(s[s.index(after: colon)...]))
        }
        if let slash = s.firstIndex(of: "/") {
            let server = String(s[..<slash])
            let share = String(s[s.index(after: slash)...]).removingPercentEncoding ?? String(s[s.index(after: slash)...])
            return (server, share)
        }
        return (s, "")
    }
}

public enum MountTable {
    public static func read() -> [MountEntry] {
        let max = 512
        let buf = UnsafeMutablePointer<dt_mount_info>.allocate(capacity: max)
        defer { buf.deallocate() }
        let n = dt_list_mounts(buf, Int32(max))
        guard n > 0 else { return [] }
        var entries: [MountEntry] = []
        for i in 0..<Int(n) {
            var m = buf[i]
            let mp = withUnsafeBytes(of: &m.mount_point) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let from = withUnsafeBytes(of: &m.mount_from) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let type = withUnsafeBytes(of: &m.fs_type) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            entries.append(MountEntry(mountPoint: mp, mountedFrom: from, fileSystem: type, totalBytes: m.total_bytes,
                                      freeBytes: m.free_bytes, availableBytes: m.avail_bytes, isLocal: m.is_local != 0,
                                      isReadOnly: m.is_read_only != 0, isRoot: m.is_root != 0 || mp == "/"))
        }
        return entries
    }

    /// Mount entry for the file system containing `path` (longest mount-point prefix).
    public static func entry(containing path: String, in entries: [MountEntry] = MountTable.read()) -> MountEntry? {
        let resolved = (path as NSString).resolvingSymlinksInPath
        return entries
            .filter { resolved == $0.mountPoint || resolved.hasPrefix($0.mountPoint.hasSuffix("/") ? $0.mountPoint : $0.mountPoint + "/") }
            .max { $0.mountPoint.count < $1.mountPoint.count }
    }
}

public enum VolumeNaming {
    public static func displayName(forMountPoint mp: String) -> String {
        let url = URL(fileURLWithPath: mp)
        #if os(macOS)
        if let name = try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName, !name.isEmpty {
            return name
        }
        #endif
        if mp == "/" { return "Root" }
        return url.lastPathComponent
    }
}
