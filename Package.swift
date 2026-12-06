// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "StudioLamp",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "StudioLamp", targets: ["StudioLamp"]),
        .executable(name: "lampctl", targets: ["lampctl"]),
        .executable(name: "smcscan", targets: ["smcscan"]),
        .executable(name: "studiolamp-helper", targets: ["StudioLampHelper"]),
        .library(name: "StudioLampCore", targets: ["StudioLampCore"]),
        .library(name: "TouchBridgeCore", targets: ["TouchBridgeCore"])
    ],
    targets: [
        .target(
            name: "StudioLampCore",
            path: "Sources/StudioLampCore"
        ),
        .target(
            name: "TouchBridgeCore",
            path: "Sources/TouchBridgeCore",
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit")
            ]
        ),
        .executableTarget(
            name: "StudioLamp",
            dependencies: ["StudioLampCore", "TouchBridgeCore"],
            path: "Sources/StudioLamp"
        ),
        .executableTarget(
            name: "lampctl",
            dependencies: ["StudioLampCore"],
            path: "Sources/lampctl"
        ),
        .executableTarget(
            name: "smcscan",
            dependencies: ["StudioLampCore"],
            path: "Sources/smcscan"
        ),
        .executableTarget(
            name: "StudioLampHelper",
            path: "Sources/StudioLampHelper"
        ),
        .testTarget(
            name: "StudioLampCoreTests",
            dependencies: ["StudioLampCore"],
            path: "Tests/StudioLampCoreTests"
        )
    ]
)
