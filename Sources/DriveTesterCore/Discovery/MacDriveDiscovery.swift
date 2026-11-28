#if os(macOS)
import DiskArbitration
import Foundation
import IOKit

/// Thin helpers around the IOKit registry.
enum IORegistry {
    static func media(bsd: String) -> io_service_t {
        guard let match = IOBSDNameMatching(kIOMainPortDefault, 0, bsd) else { return 0 }
        return IOServiceGetMatchingService(kIOMainPortDefault, match)
    }

    static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func parent(_ entry: io_registry_entry_t) -> io_registry_entry_t? {
        var p: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &p) == KERN_SUCCESS, p != 0 else { return nil }
        return p
    }

    static func conforms(_ entry: io_registry_entry_t, _ cls: String) -> Bool {
        IOObjectConformsTo(entry, cls) != 0
    }

    /// Visits `entry` and its ancestors in the service plane until `body` returns true.
    /// Retains nothing beyond the call; `body` must not keep the entry.
    static func walkUp(from entry: io_registry_entry_t, maxDepth: Int = 30, _ body: (io_registry_entry_t) -> Bool) {
        var current = entry
        IOObjectRetain(current)
        for _ in 0..<maxDepth {
            if body(current) { break }
            guard let p = parent(current) else { break }
            IOObjectRelease(current)
            current = p
        }
        IOObjectRelease(current)
    }

    /// The BSD name of the physical whole disk backing `bsd` (resolving APFS
    /// containers, partitions and CoreStorage to their physical store).
    static func physicalWholeDisk(for bsd: String) -> String? {
        let m = media(bsd: bsd)
        guard m != 0 else { return nil }
        defer { IOObjectRelease(m) }
        var previousBSD: String?
        var result: String?
        walkUp(from: m) { entry in
            if conforms(entry, "IOMedia") {
                previousBSD = property(entry, "BSD Name") as? String
                return false
            }
            if conforms(entry, "IOBlockStorageDriver") {
                result = previousBSD
                return true
            }
            return false
        }
        return result
    }

    /// Returns the first ancestor (including `entry` itself) for which `match` is true. Caller releases.
    static func ancestor(of entry: io_registry_entry_t, where match: (io_registry_entry_t) -> Bool) -> io_registry_entry_t? {
        var found: io_registry_entry_t?
        walkUp(from: entry) { e in
            if match(e) {
                IOObjectRetain(e)
                found = e
                return true
            }
            return false
        }
        return found
    }

    static func allWholeMedia() -> [String] {
        guard let cfMatch = IOServiceMatching("IOMedia") else { return [] }
        let match = cfMatch as NSMutableDictionary
        match["Whole"] = true
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match as CFDictionary, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var names: [String] = []
        while case let s = IOIteratorNext(iterator), s != 0 {
            if let bsd = property(s, "BSD Name") as? String { names.append(bsd) }
            IOObjectRelease(s)
        }
        return names
    }

    /// Whether the whole-disk IOMedia sits directly on a block storage driver (i.e. is physical, not synthesized).
    static func isPhysicalWholeDisk(_ bsd: String) -> Bool {
        let m = media(bsd: bsd)
        guard m != 0 else { return false }
        defer { IOObjectRelease(m) }
        guard let p = parent(m) else { return false }
        defer { IOObjectRelease(p) }
        return conforms(p, "IOBlockStorageDriver")
    }

    /// IOBlockStorageDriver statistics for a physical whole disk.
    static func statistics(bsd: String) -> IOStatistics? {
        let m = media(bsd: bsd)
        guard m != 0 else { return nil }
        defer { IOObjectRelease(m) }
        guard let driver = ancestor(of: m, where: { conforms($0, "IOBlockStorageDriver") }) else { return nil }
        defer { IOObjectRelease(driver) }
        guard let stats = property(driver, "Statistics") as? [String: Any] else { return nil }
        return IOStatistics.fromIOKit(stats)
    }

    struct DeviceInfo {
        var characteristics: [String: Any] = [:]
        var protocolCharacteristics: [String: Any] = [:]
        var usb: [String: Any] = [:]
        var extra: [String: String] = [:]
    }

    static func deviceInfo(bsd: String) -> DeviceInfo {
        var info = DeviceInfo()
        let m = media(bsd: bsd)
        guard m != 0 else { return info }
        defer { IOObjectRelease(m) }
        walkUp(from: m) { e in
            if info.characteristics.isEmpty, let c = property(e, "Device Characteristics") as? [String: Any] {
                info.characteristics = c
            }
            if info.protocolCharacteristics.isEmpty, let p = property(e, "Protocol Characteristics") as? [String: Any] {
                info.protocolCharacteristics = p
            }
            if info.usb.isEmpty, conforms(e, "IOUSBHostDevice") || conforms(e, "IOUSBDevice") {
                var usb: [String: Any] = [:]
                for k in ["USB Product Name", "USB Vendor Name", "kUSBProductString", "kUSBVendorString", "USB Serial Number",
                          "kUSBSerialNumberString", "idVendor", "idProduct", "Device Speed", "UsbDeviceSpeed", "bcdUSB"] {
                    if let v = property(e, k) { usb[k] = v }
                }
                info.usb = usb
                return true
            }
            if conforms(e, "IONVMeController") || conforms(e, "IOAHCIDevice") || conforms(e, "IOPCIDevice") {
                for k in ["Link Speed", "Link Width", "Negotiated Link Speed", "Negotiated Link Width"] {
                    if let v = property(e, k) { info.extra[k] = "\(v)" }
                }
            }
            return false
        }
        return info
    }
}

struct MacDriveDiscovery {
    func discover() -> [Drive] {
        let mounts = MountTable.read()
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            return DriveDiscovery.networkDrives(from: mounts)
        }

        var drives: [String: Drive] = [:]
        for bsd in IORegistry.allWholeMedia() where IORegistry.isPhysicalWholeDisk(bsd) {
            if let d = makeDrive(bsd: bsd, session: session) { drives[bsd] = d }
        }

        // Attach mounted local volumes to the physical drive that backs them.
        for m in mounts where !m.isNetwork && DriveDiscovery.isUserVisibleMount(m) {
            guard let bsd = m.bsdName, let whole = IORegistry.physicalWholeDisk(for: bsd), drives[whole] != nil else { continue }
            var volume = DriveDiscovery.makeVolume(m, bsd: bsd)
            if let desc = description(bsd: bsd, session: session), let name = desc["DAVolumeName"] as? String, !name.isEmpty {
                volume.name = name
            }
            // The sealed system snapshot and the Data volume share space; show both but avoid duplicates.
            if !(drives[whole]!.volumes.contains { $0.mountPoint == volume.mountPoint }) {
                drives[whole]!.volumes.append(volume)
            }
            if volume.isBootVolume { drives[whole]!.isBootDrive = true }
        }
        for key in drives.keys {
            drives[key]!.volumes.sort { a, b in
                if a.mountPoint == "/" { return true }
                if b.mountPoint == "/" { return false }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        return DriveDiscovery.sorted(Array(drives.values) + DriveDiscovery.networkDrives(from: mounts))
    }

    private func description(bsd: String, session: DASession) -> [String: Any]? {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd),
              let desc = DADiskCopyDescription(disk) else { return nil }
        return desc as NSDictionary as? [String: Any]
    }

    private func makeDrive(bsd: String, session: DASession) -> Drive? {
        guard let desc = description(bsd: bsd, session: session) else { return nil }
        let size = (desc["DAMediaSize"] as? NSNumber)?.uint64Value ?? 0
        guard size > 0 else { return nil }
        func str(_ k: String) -> String? {
            (desc[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        func bool(_ k: String) -> Bool { (desc[k] as? NSNumber)?.boolValue ?? false }

        let info = IORegistry.deviceInfo(bsd: bsd)
        let proto = str("DADeviceProtocol") ?? (info.protocolCharacteristics["Physical Interconnect"] as? String)
        let location = info.protocolCharacteristics["Physical Interconnect Location"] as? String
        let model = str("DADeviceModel") ?? (info.characteristics["Product Name"] as? String)?.trimmingCharacters(in: .whitespaces)
        let vendor = str("DADeviceVendor") ?? (info.characteristics["Vendor Name"] as? String)?.trimmingCharacters(in: .whitespaces)
        let serial = (info.characteristics["Serial Number"] as? String)?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        let revision = str("DADeviceRevision") ?? (info.characteristics["Product Revision Level"] as? String)
        let medium = info.characteristics["Medium Type"] as? String
        let isInternal = bool("DADeviceInternal") || location == "Internal"
        var bus = BusType.fromProtocol(proto)
        let isImage = (proto ?? "").lowercased().contains("virtual") || (model ?? "").lowercased().contains("disk image") ||
            location == "File" || (proto ?? "").lowercased().contains("disk image")
        if isImage { bus = .virtual }
        if bus == .unknown, !info.usb.isEmpty { bus = .usb }
        if bus == .unknown, ((model ?? "") + (info.extra.values.joined())).lowercased().contains("virtio") || ((desc["DADevicePath"] as? String) ?? "").contains("VirtIO") {
            bus = .virtual
        }
        if bus == .nvme && (proto ?? "").lowercased().contains("fabric") { bus = .appleFabric }

        let kind: DriveKind = isImage ? .diskImage : (isInternal ? .internal : .external)
        var props: [String: String] = [:]
        props["BSD Name"] = bsd
        if let p = proto { props["Protocol"] = p }
        if let l = location { props["Location"] = l }
        if let m = medium { props["Medium Type"] = m }
        if let c = str("DAMediaContent") { props["Partition Scheme"] = c }
        if let path = str("DADevicePath") { props["Device Path"] = path }
        for (k, v) in info.extra { props[k] = v }
        if let p = info.usb["USB Product Name"] ?? info.usb["kUSBProductString"] { props["USB Product"] = "\(p)" }
        if let v = info.usb["USB Vendor Name"] ?? info.usb["kUSBVendorString"] { props["USB Vendor"] = "\(v)" }
        if let vid = info.usb["idVendor"] as? NSNumber, let pid = info.usb["idProduct"] as? NSNumber {
            props["USB ID"] = String(format: "%04x:%04x", vid.intValue, pid.intValue)
        }
        if let speed = (info.usb["Device Speed"] ?? info.usb["UsbDeviceSpeed"]) as? NSNumber {
            props["USB Speed"] = Self.usbSpeed(speed.intValue)
        }

        let name: String
        if let v = vendor, let m = model, !m.lowercased().hasPrefix(v.lowercased()) {
            name = "\(v) \(m)"
        } else {
            name = model ?? vendor ?? str("DAMediaName").map { $0.replacingOccurrences(of: " Media", with: "") } ?? bsd
        }
        return Drive(id: bsd, bsdName: bsd, name: name, vendor: vendor, model: model, serialNumber: serial,
                     firmwareRevision: revision, kind: kind, bus: bus, capacityBytes: size,
                     blockSize: (desc["DAMediaBlockSize"] as? NSNumber)?.intValue ?? 512,
                     isSolidState: medium.map { $0.lowercased().contains("solid") },
                     isRemovable: bool("DAMediaRemovable"), isEjectable: bool("DAMediaEjectable"),
                     isWritable: bool("DAMediaWritable"), isBootDrive: false, volumes: [], properties: props)
    }

    static func usbSpeed(_ v: Int) -> String {
        switch v {
        case 0: return "Low Speed (1.5 Mb/s)"
        case 1: return "Full Speed (12 Mb/s)"
        case 2: return "High Speed (480 Mb/s)"
        case 3: return "SuperSpeed (5 Gb/s)"
        case 4: return "SuperSpeed+ (10 Gb/s)"
        case 5: return "SuperSpeed+ 2x2 (20 Gb/s)"
        default: return "\(v)"
        }
    }
}

/// Watches for drives appearing, disappearing, mounting and unmounting.
public final class DriveMonitor: @unchecked Sendable {
    private let session: DASession
    private let queue = DispatchQueue(label: "OpenDiskTester.DriveMonitor")
    private let onChange: () -> Void
    private var pending: DispatchWorkItem?

    public init?(onChange: @escaping () -> Void) {
        guard let s = DASessionCreate(kCFAllocatorDefault) else { return nil }
        session = s
        self.onChange = onChange
        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { _, ctx in
            guard let ctx = ctx else { return }
            Unmanaged<DriveMonitor>.fromOpaque(ctx).takeUnretainedValue().changed()
        }, context)
        DARegisterDiskDisappearedCallback(session, nil, { _, ctx in
            guard let ctx = ctx else { return }
            Unmanaged<DriveMonitor>.fromOpaque(ctx).takeUnretainedValue().changed()
        }, context)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, { _, _, ctx in
            guard let ctx = ctx else { return }
            Unmanaged<DriveMonitor>.fromOpaque(ctx).takeUnretainedValue().changed()
        }, context)
        DASessionSetDispatchQueue(session, queue)
    }

    deinit {
        DASessionSetDispatchQueue(session, nil)
    }

    /// Coalesces bursts of callbacks (attaching one disk produces many).
    private func changed() {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.onChange() }
        pending = item
        queue.asyncAfter(deadline: .now() + 0.75, execute: item)
    }
}

/// Unmount / mount helpers used around destructive tests.
public enum DiskUtil {
    @discardableResult
    public static func unmountDisk(_ bsd: String) throws -> String {
        let r = try Shell.run("/usr/sbin/diskutil", ["unmountDisk", "/dev/\(bsd)"], timeout: 120)
        if r.status != 0 {
            throw DriveTesterError("diskutil unmountDisk failed: \(r.errorOutput.isEmpty ? r.output : r.errorOutput)")
        }
        return r.output
    }

    public static func mountDisk(_ bsd: String) {
        _ = try? Shell.run("/usr/sbin/diskutil", ["mountDisk", "/dev/\(bsd)"], timeout: 120)
    }

    public static func info(_ bsd: String) -> [String: Any]? {
        guard let r = try? Shell.run("/usr/sbin/diskutil", ["info", "-plist", bsd], timeout: 30), r.status == 0 else { return nil }
        return (try? PropertyListSerialization.propertyList(from: r.stdout, format: nil)) as? [String: Any]
    }
}
#endif

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
