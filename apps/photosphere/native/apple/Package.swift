// swift-tools-version:5.5

// The tests of the macOS and iOS native apps' sampler (Sources/PhotosphereSystemMetrics/SystemMetrics.swift), which both Xcode projects
// compile. They run on a Mac with `swift test` in this directory. The sampler calls three functions of the core's library, which this
// package replaces with stand-ins (Sources/CTelemetry/stub.c) that record what they were called with.

import PackageDescription

let package = Package(
    name: "PhotosphereSystemMetrics",
    platforms: [
        .macOS(.v11),
    ],
    targets: [
        .target(
            name: "CTelemetry"
        ),
        .target(
            name: "PhotosphereSystemMetrics",
            dependencies: ["CTelemetry"]
        ),
        .testTarget(
            name: "SystemMetricsTests",
            dependencies: ["PhotosphereSystemMetrics", "CTelemetry"]
        ),
    ]
)
