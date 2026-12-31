// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "check-yo-self",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "CheckYoSelfCore", targets: ["CheckYoSelfCore"]),
        .library(name: "CheckYoSelfRuntime", targets: ["CheckYoSelfRuntime"]),
        .executable(name: "check-yo-self", targets: ["CheckYoSelfApp"])
    ],
    targets: [
        .target(
            name: "CheckYoSelfCore",
            path: "Sources/CheckYoSelfCore"
        ),
        .target(
            name: "CheckYoSelfRuntime",
            dependencies: ["CheckYoSelfCore"],
            path: "Sources/CheckYoSelfRuntime",
            linkerSettings: [
                .linkedFramework("CoreMedia"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "CheckYoSelfApp",
            dependencies: ["CheckYoSelfCore", "CheckYoSelfRuntime"],
            path: "Sources/CheckYoSelfApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("Vision"),
                .linkedFramework("CoreMediaIO"),
                .linkedFramework("IOKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "CheckYoSelfCoreTests",
            dependencies: ["CheckYoSelfCore"],
            path: "Tests/CheckYoSelfCoreTests"
        ),
        .testTarget(
            name: "CheckYoSelfRuntimeTests",
            dependencies: ["CheckYoSelfCore", "CheckYoSelfRuntime"],
            path: "Tests/CheckYoSelfRuntimeTests"
        )
    ]
)
