// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "check-yo-self",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "CheckYoSelfCore", targets: ["CheckYoSelfCore"]),
        .executable(name: "check-yo-self", targets: ["CheckYoSelfApp"])
    ],
    targets: [
        .target(
            name: "CheckYoSelfCore",
            path: "Sources/CheckYoSelfCore"
        ),
        .executableTarget(
            name: "CheckYoSelfApp",
            dependencies: ["CheckYoSelfCore"],
            path: "Sources/CheckYoSelfApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Vision"),
                .linkedFramework("CoreMediaIO"),
                .linkedFramework("CoreMotion"),
                .linkedFramework("IOKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "CheckYoSelfCoreTests",
            dependencies: ["CheckYoSelfCore"],
            path: "Tests/CheckYoSelfCoreTests"
        )
    ]
)
