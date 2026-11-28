@testable import DriveTesterCore
import Foundation
import XCTest

final class ParserTests: XCTestCase {
    func testNVMeHealthLogParsing() throws {
        var b = [UInt8](repeating: 0, count: 512)
        b[0] = 0x04                     // reliability degraded
        b[1] = 0x3A; b[2] = 0x01        // 314 K = 41 °C
        b[3] = 100; b[4] = 10; b[5] = 3
        b[32] = 0x10; b[33] = 0x27      // data units read = 10000
        b[128] = 0xE8; b[129] = 0x03    // power on hours = 1000
        b[160] = 7                      // media errors
        b[200] = 0x40; b[201] = 0x01    // sensor 1 = 320 K
        let log = try XCTUnwrap(NVMeHealthLog.parse(b))
        XCTAssertEqual(log.temperatureCelsius, 41)
        XCTAssertEqual(log.availableSparePercent, 100)
        XCTAssertEqual(log.percentageUsed, 3)
        XCTAssertEqual(log.dataUnitsRead, 10000)
        XCTAssertEqual(log.bytesRead, 10000 * 512_000)
        XCTAssertEqual(log.powerOnHours, 1000)
        XCTAssertEqual(log.mediaErrors, 7)
        XCTAssertEqual(log.temperatureSensorsKelvin, [320])
        XCTAssertEqual(log.criticalWarningDescriptions.count, 1)

        var report = DiagnosticsReport(driveID: "disk0")
        report.nvme = log
        report.smartStatus = .passing
        HealthAssessment.evaluate(&report)
        XCTAssertEqual(report.grade, .bad)
        XCTAssertTrue(report.findings.contains { $0.title.contains("Media errors") })
    }

    func testNVMe128BitCountersSaturate() throws {
        var b = [UInt8](repeating: 0, count: 512)
        b[48 + 9] = 1 // high 64 bits non-zero
        XCTAssertEqual(try XCTUnwrap(NVMeHealthLog.parse(b)).dataUnitsWritten, UInt64.max)
    }

    func testNVMeIdentity() throws {
        var b = [UInt8](repeating: 0x20, count: 4096)
        let serial = Array("S4EWNX0R123456".utf8), model = Array("Samsung SSD 970 EVO Plus 1TB".utf8), fw = Array("2B2QEXM7".utf8)
        b.replaceSubrange(4..<(4 + serial.count), with: serial)
        b.replaceSubrange(24..<(24 + model.count), with: model)
        b.replaceSubrange(64..<(64 + fw.count), with: fw)
        let id = try XCTUnwrap(NVMeIdentity.parse(b))
        XCTAssertEqual(id.serialNumber, "S4EWNX0R123456")
        XCTAssertEqual(id.modelNumber, "Samsung SSD 970 EVO Plus 1TB")
        XCTAssertEqual(id.firmwareRevision, "2B2QEXM7")
    }

    func testATASMARTParsing() {
        var data = [UInt8](repeating: 0, count: 512)
        var th = [UInt8](repeating: 0, count: 512)
        func put(_ slot: Int, id: UInt8, flags: UInt16, cur: UInt8, worst: UInt8, raw: UInt64, thresh: UInt8) {
            let o = 2 + slot * 12
            data[o] = id
            data[o + 1] = UInt8(flags & 0xFF); data[o + 2] = UInt8(flags >> 8)
            data[o + 3] = cur; data[o + 4] = worst
            for k in 0..<6 { data[o + 5 + k] = UInt8((raw >> (8 * UInt64(k))) & 0xFF) }
            th[o] = id; th[o + 1] = thresh
        }
        put(0, id: 5, flags: 0x33, cur: 100, worst: 100, raw: 24, thresh: 10)
        put(1, id: 9, flags: 0x32, cur: 95, worst: 95, raw: 12_345, thresh: 0)
        put(2, id: 194, flags: 0x22, cur: 64, worst: 40, raw: 0x0028_0012_0024, thresh: 0)
        put(3, id: 197, flags: 0x12, cur: 100, worst: 100, raw: 3, thresh: 0)
        put(4, id: 1, flags: 0x0B, cur: 5, worst: 5, raw: 0, thresh: 6) // failing now
        let attrs = ATASMARTParser.parse(data: data, thresholds: th)
        XCTAssertEqual(attrs.count, 5)
        XCTAssertEqual(attrs[0].name, "Reallocated Sectors Count")
        XCTAssertEqual(attrs[0].raw, 24)
        XCTAssertTrue(attrs[0].isPrefailure)
        XCTAssertEqual(attrs[1].displayRaw, "12345 h")
        XCTAssertEqual(attrs[2].displayRaw, "36 °C")
        XCTAssertTrue(attrs[4].isFailingNow)
        XCTAssertFalse(attrs[0].isFailingNow)

        var report = DiagnosticsReport(driveID: "disk2")
        report.ataAttributes = attrs
        report.smartStatus = .failing
        HealthAssessment.evaluate(&report)
        XCTAssertEqual(report.grade, .bad)
        XCTAssertTrue(report.findings.contains { $0.title == "Pending sectors" })
        XCTAssertTrue(report.findings.contains { $0.severity == .fatal })
    }

    func testDegradationBetweenSnapshots() {
        var before = DiagnosticsReport(driveID: "disk2")
        before.ataAttributes = [ATASMARTAttribute(id: 5, name: "Reallocated Sectors Count", flags: 0x33, current: 100, worst: 100, threshold: 10, raw: 1)]
        before.ioStatistics = IOStatistics()
        var after = before
        after.ataAttributes[0].raw = 9
        after.ioStatistics?.readErrors = 2
        let d = HealthAssessment.degradation(from: before, to: after)
        XCTAssertTrue(d.contains { $0.title.contains("Reallocated") && $0.severity == .error })
        XCTAssertTrue(d.contains { $0.title.contains("Read errors") })
        XCTAssertTrue(HealthAssessment.degradation(from: before, to: before).isEmpty)
    }

    func testSmartctlJSON() throws {
        let json = """
        {
          "model_name": "WDC WD40EFRX-68N32N0",
          "serial_number": "WD-WCC7K0000000",
          "firmware_version": "82.00A82",
          "rotation_rate": 5400,
          "smart_status": {"passed": true},
          "temperature": {"current": 34},
          "power_on_time": {"hours": 23011},
          "power_cycle_count": 120,
          "ata_smart_attributes": {"table": [
            {"id": 5, "name": "Reallocated_Sector_Ct", "value": 200, "worst": 200, "thresh": 140, "flags": {"value": 51}, "raw": {"value": 0, "string": "0"}},
            {"id": 197, "name": "Current_Pending_Sector", "value": 200, "worst": 200, "thresh": 0, "flags": {"value": 50}, "raw": {"value": 2, "string": "2"}}
          ]}
        }
        """
        var report = DiagnosticsReport(driveID: "disk3")
        XCTAssertTrue(SmartctlParser.apply(json: Data(json.utf8), to: &report))
        XCTAssertEqual(report.smartStatus, .passing)
        XCTAssertEqual(report.temperatureCelsius, 34)
        XCTAssertEqual(report.powerOnHours, 23011)
        XCTAssertEqual(report.ataAttributes.count, 2)
        XCTAssertEqual(report.ataAttributes[1].name, "Current Pending Sector")
        XCTAssertTrue(report.properties.contains { $0.key == "Rotation Rate" && $0.value == "5400 rpm" })
        HealthAssessment.evaluate(&report)
        XCTAssertEqual(report.grade, .bad) // pending sectors
    }

    func testSmartctlNVMeJSON() throws {
        let json = """
        {"smart_status":{"passed":true},
         "nvme_smart_health_information_log":{"critical_warning":0,"temperature":38,"available_spare":100,
           "available_spare_threshold":10,"percentage_used":85,"data_units_read":1000,"data_units_written":2000,
           "host_reads":1,"host_writes":2,"controller_busy_time":3,"power_cycles":4,"power_on_hours":5,
           "unsafe_shutdowns":6,"media_errors":0,"num_err_log_entries":0,"temperature_sensors":[38,40]}}
        """
        var report = DiagnosticsReport(driveID: "disk0")
        XCTAssertTrue(SmartctlParser.apply(json: Data(json.utf8), to: &report))
        XCTAssertEqual(report.nvme?.temperatureCelsius, 38)
        XCTAssertEqual(report.nvme?.temperatureSensorsKelvin, [311, 313])
        HealthAssessment.evaluate(&report)
        XCTAssertEqual(report.grade, .caution) // 85% used
    }

    func testIOStatisticsFromIOKitDictionary() {
        let s = IOStatistics.fromIOKit(["Bytes (Read)": NSNumber(value: 1000), "Errors (Read)": NSNumber(value: 2),
                                        "Retries (Write)": NSNumber(value: 3), "Operations (Read)": NSNumber(value: 10),
                                        "Total Time (Read)": NSNumber(value: 1_000_000)])
        XCTAssertEqual(s.bytesRead, 1000)
        XCTAssertEqual(s.readErrors, 2)
        XCTAssertEqual(s.writeRetries, 3)
        XCTAssertEqual(s.averageReadLatencyNanos, 100_000)
    }

    func testValueParsers() {
        XCTAssertEqual(ValueParser.bytes("512M"), 512 << 20)
        XCTAssertEqual(ValueParser.bytes("10G"), 10 << 30)
        XCTAssertEqual(ValueParser.bytes("1.5TB"), UInt64(1.5 * 1_099_511_627_776))
        XCTAssertEqual(ValueParser.bytes("4096"), 4096)
        XCTAssertNil(ValueParser.bytes("abc"))
        XCTAssertEqual(ValueParser.seconds("90"), 90)
        XCTAssertEqual(ValueParser.seconds("30m"), 1800)
        XCTAssertEqual(ValueParser.seconds("1h30m"), 5400)
        XCTAssertEqual(ValueParser.seconds("2d"), 172_800)
        XCTAssertNil(ValueParser.seconds("5x"))
        XCTAssertEqual(ValueParser.stage("surface-read"), .surfaceRead)
        XCTAssertEqual(ValueParser.stage("fill"), .fillVerify)
        XCTAssertEqual(ValueParser.profile("burn-in"), .burnIn)
    }

    func testNetworkMountParsing() {
        let smb = MountEntry(mountPoint: "/Volumes/Media", mountedFrom: "//alice@nas.local/Media%20Share", fileSystem: "smbfs",
                             totalBytes: 0, freeBytes: 0, availableBytes: 0, isLocal: false, isReadOnly: false, isRoot: false)
        XCTAssertTrue(smb.isNetwork)
        XCTAssertEqual(smb.networkLocation.server, "nas.local")
        XCTAssertEqual(smb.networkLocation.share, "Media Share")
        XCTAssertNil(smb.bsdName)

        let nfs = MountEntry(mountPoint: "/Volumes/nfs", mountedFrom: "server:/export/data", fileSystem: "nfs",
                             totalBytes: 0, freeBytes: 0, availableBytes: 0, isLocal: false, isReadOnly: false, isRoot: false)
        XCTAssertEqual(nfs.networkLocation.server, "server")
        XCTAssertEqual(nfs.networkLocation.share, "/export/data")

        let local = MountEntry(mountPoint: "/Volumes/USB", mountedFrom: "/dev/disk4s1", fileSystem: "exfat",
                               totalBytes: 0, freeBytes: 0, availableBytes: 0, isLocal: true, isReadOnly: false, isRoot: false)
        XCTAssertFalse(local.isNetwork)
        XCTAssertEqual(local.bsdName, "disk4s1")

        let drives = DriveDiscovery.networkDrives(from: [smb, local])
        XCTAssertEqual(drives.count, 1)
        XCTAssertEqual(drives.first?.kind, .network)
        XCTAssertEqual(drives.first?.properties["Protocol"], "SMB")
    }

    func testStatSharesParsing() {
        let out = """
        ==================================================================================================
        SHARE                         ATTRIBUTE TYPE                VALUE
        ==================================================================================================
        Media
                                      SERVER_NAME                   nas.local
                                      SMB_NEGOTIATE                 SMBV_NEG_SMB1_ENABLED
                                      SMB_VERSION                   SMB_3.1.1
                                      SIGNING_SUPPORTED             TRUE
                                      ENCRYPTION_REQUIRED           FALSE
        --------------------------------------------------------------------------------------------------
        """
        let kv = SystemDiagnosticsProvider.parseStatShares(out)
        XCTAssertTrue(kv.contains { $0.key == "Smb Version" && $0.value == "SMB_3.1.1" })
        XCTAssertTrue(kv.contains { $0.key == "Server Name" && $0.value == "nas.local" })
    }

    func testDriveResolutionByPathAndName() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let resolvedDir = (dir as NSString).resolvingSymlinksInPath
        let parent = (resolvedDir as NSString).deletingLastPathComponent
        let vol = Volume(name: "Tmp", mountPoint: parent, mountedFrom: "/dev/disk7s1", bsdName: "disk7s1", fileSystem: "apfs",
                         totalBytes: 1, freeBytes: 1, availableBytes: 1, isWritable: true, isNetwork: false, isBootVolume: false)
        let drive = Drive(id: "disk7", bsdName: "disk7", name: "Seven", kind: .external, bus: .usb, capacityBytes: 1, volumes: [vol])
        XCTAssertEqual(DriveResolver.resolve("disk7", in: [drive])?.drive.id, "disk7")
        XCTAssertEqual(DriveResolver.resolve("/dev/rdisk7", in: [drive])?.drive.id, "disk7")
        XCTAssertEqual(DriveResolver.resolve("disk7s1", in: [drive])?.volume?.bsdName, "disk7s1")
        let byPath = try XCTUnwrap(DriveResolver.resolve(dir, in: [drive]))
        XCTAssertEqual(byPath.drive.id, "disk7")
        XCTAssertNotNil(byPath.testDirectory)
        XCTAssertNil(DriveResolver.resolve("disk99", in: [drive]))
    }

    func testDiscoveryRuns() {
        // Smoke test against the real machine: must not crash and must find at least one volume.
        let drives = DriveDiscovery.discoverDrives()
        #if os(macOS)
        XCTAssertFalse(drives.isEmpty, "expected at least one drive")
        XCTAssertTrue(drives.contains { $0.isBootDrive }, "the startup disk should be found: \(drives.map(\.id))")
        XCTAssertTrue(drives.contains { !$0.volumes.isEmpty })
        #else
        _ = drives
        #endif
        // Any folder resolves, even outside known drives.
        let tmp = try? makeTempDirectory()
        if let tmp = tmp {
            XCTAssertNotNil(DriveResolver.resolve(tmp, in: drives))
            try? FileManager.default.removeItem(atPath: tmp)
        }
    }
}
