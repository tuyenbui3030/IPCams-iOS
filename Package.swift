// swift-tools-version: 5.10

import PackageDescription

let package = Package(
    name: "IPCams",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "IPCamsCore",
            targets: ["IPCamsCore"]
        ),
        .library(
            name: "IPCamsNetwork",
            targets: ["IPCamsNetwork"]
        ),
        .library(
            name: "IPCamsMedia",
            targets: ["IPCamsMedia"]
        ),
        .library(
            name: "IPCamsAnalytics",
            targets: ["IPCamsAnalytics"]
        )
    ],
    targets: [
        .target(
            name: "IPCamsCore",
            path: "Packages/IPCamsCore/Sources/IPCamsCore"
        ),
        .testTarget(
            name: "IPCamsCoreTests",
            dependencies: ["IPCamsCore"],
            path: "Packages/IPCamsCore/Tests/IPCamsCoreTests"
        ),
        .target(
            name: "IPCamsNetwork",
            dependencies: ["IPCamsCore"],
            path: "Packages/IPCamsNetwork/Sources/IPCamsNetwork"
        ),
        .testTarget(
            name: "IPCamsNetworkTests",
            dependencies: ["IPCamsNetwork", "IPCamsCore"],
            path: "Packages/IPCamsNetwork/Tests/IPCamsNetworkTests"
        ),
        .target(
            name: "IPCamsMedia",
            dependencies: ["IPCamsCore", "IPCamsNetwork"],
            path: "Packages/IPCamsMedia/Sources/IPCamsMedia"
        ),
        .testTarget(
            name: "IPCamsMediaTests",
            dependencies: ["IPCamsMedia", "IPCamsCore", "IPCamsNetwork"],
            path: "Packages/IPCamsMedia/Tests/IPCamsMediaTests"
        ),
        .target(
            name: "IPCamsAnalytics",
            dependencies: ["IPCamsCore", "IPCamsMedia"],
            path: "Packages/IPCamsAnalytics/Sources/IPCamsAnalytics"
        ),
        .testTarget(
            name: "IPCamsAnalyticsTests",
            dependencies: ["IPCamsAnalytics", "IPCamsCore", "IPCamsMedia"],
            path: "Packages/IPCamsAnalytics/Tests/IPCamsAnalyticsTests"
        )
    ]
)
