// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "facelapse",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "FacelapseObjC"),
        .target(
            name: "FacelapseCore", dependencies: ["FacelapseObjC"],
            // Optimised in debug builds too: exports and photo matching loop
            // over every pixel, some 20 times slower without it.
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .executableTarget(
            name: "facelapse",
            dependencies: ["FacelapseCore"]
        ),
        .executableTarget(
            name: "facelapse-player",
            dependencies: ["FacelapseCore"]
        ),
        .target(
            name: "FacelapseTestSupport",
            dependencies: ["FacelapseCore"],
            path: "Tests/FacelapseTestSupport",
            exclude: ["MonaLisa.jpg"]
        ),
        .testTarget(
            name: "FacelapseCoreTests",
            dependencies: ["FacelapseCore", "FacelapseTestSupport"]
        ),
        .testTarget(
            name: "FacelapsePlayerTests",
            dependencies: ["FacelapseCore", "FacelapseTestSupport", "facelapse-player"]
        ),
        // Runs the packaged app itself: see EndToEndTests.swift.
        .testTarget(
            name: "FacelapseEndToEndTests",
            dependencies: ["FacelapseTestSupport"],
            path: "Tests/EndToEnd",
            exclude: ["Driver.m", "Photos"]
        ),
    ]
)
