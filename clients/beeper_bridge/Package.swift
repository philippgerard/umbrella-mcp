// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "UmbrellaBeeperBridge",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "UmbrellaBeeperBridge", targets: ["UmbrellaBeeperBridge"]),
        .executable(name: "UmbrellaBeeperBridgeApp", targets: ["UmbrellaBeeperBridgeApp"]),
    ],
    targets: [
        .target(
            name: "UmbrellaBeeperBridge",
            linkerSettings: [
                .linkedFramework("CryptoKit"),
                .linkedFramework("Security"),
            ]
        ),
        .executableTarget(
            name: "UmbrellaBeeperBridgeApp",
            dependencies: ["UmbrellaBeeperBridge"],
            resources: [.process("Resources")],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .testTarget(
            name: "UmbrellaBeeperBridgeTests",
            dependencies: ["UmbrellaBeeperBridge"]
        ),
    ]
)
