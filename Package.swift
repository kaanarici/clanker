// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Clanker",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "ClankerCore", targets: ["ClankerCore"]),
        .library(name: "ClankerUI", targets: ["ClankerUI"]),
        .executable(name: "clanker", targets: ["ClankerApp"]),
        .executable(name: "clanker-probe", targets: ["ClankerProbe"])
    ],
    targets: [
        .target(
            name: "ClankerCore",
            path: "Sources/ClankerCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "ClankerUI",
            dependencies: ["ClankerCore"],
            path: "Sources/ClankerUI",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "ClankerApp",
            dependencies: ["ClankerCore", "ClankerUI"],
            path: "Sources/ClankerApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "ClankerProbe",
            dependencies: ["ClankerCore", "ClankerUI"],
            path: "Sources/ClankerProbe",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "ClankerCoreTests",
            dependencies: ["ClankerCore", "ClankerUI"],
            path: "Tests/ClankerCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
