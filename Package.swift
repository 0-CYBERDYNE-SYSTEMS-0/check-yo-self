// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TooClose",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "TooCloseCore", targets: ["TooCloseCore"]),
        .executable(name: "TooClose", targets: ["TooCloseApp"])
    ],
    targets: [
        .target(
            name: "TooCloseCore",
            path: "Sources/TooCloseCore"
        ),
        .executableTarget(
            name: "TooCloseApp",
            dependencies: ["TooCloseCore"],
            path: "Sources/TooCloseApp",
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
            name: "TooCloseCoreTests",
            dependencies: ["TooCloseCore"],
            path: "Tests/TooCloseCoreTests"
        )
    ]
)
