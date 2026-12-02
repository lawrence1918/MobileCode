// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MobileCodeCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "MobileCodeCore",
            targets: ["MobileCodeCore"]
        ),
        .library(
            name: "CQEMUBridge",
            targets: ["CQEMUBridge"]
        ),
        .library(
            name: "CGit2Bridge",
            targets: ["CGit2Bridge"]
        ),
    ],
    targets: [
        .target(
            name: "CQEMUBridge",
            path: "Sources/CQEMUBridge",
            publicHeadersPath: "include",
            cSettings: [
                .define("MOBILECODE_EMBEDDED_BRIDGE", to: "1"),
            ]
        ),
        .target(
            name: "CGit2Bridge",
            path: "Sources/CGit2Bridge",
            publicHeadersPath: "include"
        ),
        .target(
            name: "MobileCodeCore",
            dependencies: ["CQEMUBridge", "CGit2Bridge"],
            path: "Sources/MobileCodeCore",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
        .testTarget(
            name: "MobileCodeCoreTests",
            dependencies: ["MobileCodeCore"],
            path: "Tests/MobileCodeCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
