// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "KazeMac",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "KazeCore", targets: ["KazeCore"]),
        .executable(name: "KazeMac", targets: ["KazeMac"])
    ],
    targets: [
        .target(
            name: "KazeCore",
            path: "Sources/KazeCore"
        ),
        .executableTarget(
            name: "KazeMac",
            dependencies: ["KazeCore"],
            path: "Sources/KazeMac",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("Network"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreImage"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "KazeCoreTests",
            dependencies: ["KazeCore"],
            path: "Tests/KazeCoreTests"
        )
    ]
)
