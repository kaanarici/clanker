// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ComputahLive",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "ComputahLiveCore", targets: ["ComputahLiveCore"]),
        .library(name: "ComputahLiveUI", targets: ["ComputahLiveUI"]),
        .executable(name: "computah-live", targets: ["ComputahLiveApp"]),
        .executable(name: "computah-live-probe", targets: ["ComputahLiveProbe"])
    ],
    targets: [
        .target(
            name: "ComputahLiveCore",
            path: "Sources/ComputahLiveCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "ComputahLiveUI",
            dependencies: ["ComputahLiveCore"],
            path: "Sources/ComputahLiveUI",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "ComputahLiveApp",
            dependencies: ["ComputahLiveCore", "ComputahLiveUI"],
            path: "Sources/ComputahLiveApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "ComputahLiveProbe",
            dependencies: ["ComputahLiveCore", "ComputahLiveUI"],
            path: "Sources/ComputahLiveProbe",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "ComputahLiveCoreTests",
            dependencies: ["ComputahLiveCore", "ComputahLiveUI"],
            path: "Tests/ComputahLiveCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
