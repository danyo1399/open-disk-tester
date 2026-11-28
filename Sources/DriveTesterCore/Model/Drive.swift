import Foundation

/// High-level category used to group drives in the UI.
public enum DriveKind: String, Codable, CaseIterable, Sendable {
    case `internal`
    case external
    case network
    case diskImage
    case other

    public var displayName: String {
        switch self {
        case .internal: return "Internal"
        case .external: return "External & USB"
        case .network: return "Network"
        case .diskImage: return "Disk Images"
        case .other: return "Other"
        }
    }
}

/// Physical (or logical) interconnect of a drive.
public enum BusType: String, Codable, Sendable {
    case nvme = "PCIe / NVMe"
    case appleFabric = "Apple Fabric"
    case sata = "SATA"
    case usb = "USB"
    case thunderbolt = "Thunderbolt"
    case firewire = "FireWire"
    case sas = "SAS"
    case sdCard = "SD Card"
    case network = "Network"
    case virtual = "Virtual"
    case unknown = "Unknown"

    /// Maps the DiskArbitration `DADeviceProtocol` / IOKit "Physical Interconnect" string.
    public static func fromProtocol(_ value: String?) -> BusType {
        guard let v = value?.lowercased() else { return .unknown }
        if v.contains("usb") { return .usb }
        if v.contains("nvme") || v.contains("pci") { return .nvme }
        if v.contains("fabric") { return .appleFabric }
        if v.contains("sata") || v == "ata" || v.contains("serial ata") { return .sata }
        if v.contains("thunderbolt") { return .thunderbolt }
        if v.contains("firewire") || v.contains("1394") { return .firewire }
        if v.contains("sas") || v.contains("scsi") { return .sas }
        if v.contains("secure digital") || v.contains("sd") { return .sdCard }
        if v.contains("virtual") || v.contains("disk image") { return .virtual }
        return .unknown
    }
}

/// A mounted file system that belongs to a drive.
public struct Volume: Codable, Hashable, Identifiable, Sendable {
    public var id: String { mountPoint }
    public var name: String
    public var mountPoint: String
    public var mountedFrom: String
    public var bsdName: String?
    public var fileSystem: String
    public var totalBytes: UInt64
    public var freeBytes: UInt64
    public var availableBytes: UInt64
    public var isWritable: Bool
    public var isNetwork: Bool
    public var isBootVolume: Bool

    public init(name: String, mountPoint: String, mountedFrom: String, bsdName: String?, fileSystem: String,
                totalBytes: UInt64, freeBytes: UInt64, availableBytes: UInt64, isWritable: Bool,
                isNetwork: Bool, isBootVolume: Bool) {
        self.name = name
        self.mountPoint = mountPoint
        self.mountedFrom = mountedFrom
        self.bsdName = bsdName
        self.fileSystem = fileSystem
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
        self.availableBytes = availableBytes
        self.isWritable = isWritable
        self.isNetwork = isNetwork
        self.isBootVolume = isBootVolume
    }

    public var usedBytes: UInt64 { totalBytes > freeBytes ? totalBytes - freeBytes : 0 }

    /// Space always left free during file-level tests: generous on the startup
    /// volume (macOS needs room for swap, caches and updates), small enough on
    /// tiny flash drives that they can still be filled almost completely.
    public var recommendedReserveBytes: UInt64 {
        if isBootVolume { return max(4 << 30, totalBytes / 50) }
        return min(512 << 20, max(8 << 20, totalBytes / 50))
    }

    /// Directory in which file-level tests place their scratch files.
    /// The macOS boot volume's root is read-only (sealed system volume), so
    /// tests on the boot drive run inside the user's temporary directory, which
    /// lives on the writable Data volume.
    public var defaultTestDirectory: String {
        if isBootVolume || mountPoint == "/" || mountPoint == "/System/Volumes/Data" {
            return NSTemporaryDirectory()
        }
        if !FileManager.default.isWritableFile(atPath: mountPoint),
           let home = ProcessInfo.processInfo.environment["HOME"], home.hasPrefix(mountPoint == "/" ? "/" : mountPoint + "/") {
            return NSTemporaryDirectory()
        }
        return mountPoint
    }
}

/// A physical drive, a disk image, or a network share.
public struct Drive: Codable, Hashable, Identifiable, Sendable {
    /// Stable identifier: the whole-disk BSD name ("disk4") or "net:<mount point>".
    public var id: String
    public var bsdName: String?
    public var name: String
    public var vendor: String?
    public var model: String?
    public var serialNumber: String?
    public var firmwareRevision: String?
    public var kind: DriveKind
    public var bus: BusType
    public var capacityBytes: UInt64
    public var blockSize: Int
    public var isSolidState: Bool?
    public var isRemovable: Bool
    public var isEjectable: Bool
    public var isWritable: Bool
    public var isBootDrive: Bool
    public var volumes: [Volume]
    /// Extra descriptive properties (key/value) shown in the UI and reports.
    public var properties: [String: String]

    public init(id: String, bsdName: String?, name: String, vendor: String? = nil, model: String? = nil,
                serialNumber: String? = nil, firmwareRevision: String? = nil, kind: DriveKind, bus: BusType,
                capacityBytes: UInt64, blockSize: Int = 512, isSolidState: Bool? = nil, isRemovable: Bool = false,
                isEjectable: Bool = false, isWritable: Bool = true, isBootDrive: Bool = false,
                volumes: [Volume] = [], properties: [String: String] = [:]) {
        self.id = id
        self.bsdName = bsdName
        self.name = name
        self.vendor = vendor
        self.model = model
        self.serialNumber = serialNumber
        self.firmwareRevision = firmwareRevision
        self.kind = kind
        self.bus = bus
        self.capacityBytes = capacityBytes
        self.blockSize = blockSize
        self.isSolidState = isSolidState
        self.isRemovable = isRemovable
        self.isEjectable = isEjectable
        self.isWritable = isWritable
        self.isBootDrive = isBootDrive
        self.volumes = volumes
        self.properties = properties
    }

    /// Raw (character) device node, which bypasses the buffer cache on macOS.
    public var rawDevicePath: String? {
        guard let bsd = bsdName else { return nil }
        #if os(macOS)
        return "/dev/r\(bsd)"
        #else
        return "/dev/\(bsd)"
        #endif
    }

    public var blockDevicePath: String? { bsdName.map { "/dev/\($0)" } }

    /// Whether raw-device surface scans make sense for this drive.
    public var supportsSurfaceScan: Bool { bsdName != nil && kind != .network }

    /// Destructive whole-device tests are only allowed on non-boot, non-network drives.
    public var allowsDestructiveTests: Bool {
        supportsSurfaceScan && !isBootDrive && isWritable
    }

    public var writableVolumes: [Volume] { volumes.filter { $0.isWritable } }

    public var symbolName: String {
        switch kind {
        case .internal: return "internaldrive"
        case .external: return bus == .usb ? "externaldrive.connected.to.line.below" : "externaldrive"
        case .network: return "server.rack"
        case .diskImage: return "opticaldiscdrive"
        case .other: return "questionmark.square.dashed"
        }
    }
}
