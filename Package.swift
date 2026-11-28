// swift-tools-version:5.9
import PackageDescription

// Open Disk Tester
//
// - CDriveKit:        low-level C shims (uncached I/O, device geometry, IOKit SMART plug-ins)
// - DriveTesterCore:  drive discovery, diagnostics, test engine, reports (macOS; core logic also builds on Linux)
// - drivetester:      command-line front end (also used as the privileged helper for raw-device tests)
// - OpenDiskTester:   native SwiftUI macOS application

var products: [Product] = [
    .library(name: "DriveTesterCore", targets: ["DriveTesterCore"]),
    .executable(name: "drivetester", targets: ["drivetester"]),
]

var targets: [Target] = [
    .target(
        name: "CDriveKit",
        path: "Sources/CDriveKit",
        linkerSettings: [
            .linkedFramework("IOKit", .when(platforms: [.macOS])),
            .linkedFramework("CoreFoundation", .when(platforms: [.macOS])),
        ]
    ),
    .target(
        name: "DriveTesterCore",
        dependencies: ["CDriveKit"],
        path: "Sources/DriveTesterCore",
        linkerSettings: [
            .linkedFramework("IOKit", .when(platforms: [.macOS])),
            .linkedFramework("DiskArbitration", .when(platforms: [.macOS])),
        ]
    ),
    .executableTarget(
        name: "drivetester",
        dependencies: ["DriveTesterCore"],
        path: "Sources/drivetester"
    ),
    .testTarget(
        name: "DriveTesterCoreTests",
        dependencies: ["DriveTesterCore"],
        path: "Tests/DriveTesterCoreTests"
    ),
]

#if os(macOS)
products.append(.executable(name: "OpenDiskTester", targets: ["OpenDiskTester"]))
targets.append(
    .executableTarget(
        name: "OpenDiskTester",
        dependencies: ["DriveTesterCore"],
        path: "Sources/OpenDiskTester",
        exclude: ["Info.plist"]
    )
)
#endif

let package = Package(
    name: "OpenDiskTester",
    platforms: [.macOS(.v13)],
    products: products,
    targets: targets
)
