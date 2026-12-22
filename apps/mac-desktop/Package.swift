// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GanclawDesktop",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GanclawDesktopCore", targets: ["GanclawDesktopCore"]),
        .executable(name: "GanclawDesktop", targets: ["GanclawDesktop"]),
    ],
    targets: [
        .target(
            name: "GanclawDesktopCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "GanclawDesktop",
            dependencies: ["GanclawDesktopCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "GanclawDesktopTests",
            dependencies: ["GanclawDesktopCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
