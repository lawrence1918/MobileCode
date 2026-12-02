// swift-tools-version: 6.0
import PackageDescription

/// SwiftUI front end for MobileCode (opencode-inspired TUI aesthetic, skinnable).
/// Depends on the engine package in `host/`.
let package = Package(
    name: "MobileCodeUI",
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS(.v17),
    ],
    products: [
        .library(name: "MobileCodeUI", targets: ["MobileCodeUI"]),
    ],
    dependencies: [
        .package(name: "MobileCodeCore", path: "../../host"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.11.2"),
    ],
    targets: [
        .target(
            name: "MobileCodeUI",
            dependencies: [
                .product(name: "MobileCodeCore", package: "MobileCodeCore"),
                .product(name: "CQEMUBridge", package: "MobileCodeCore"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            path: "Sources/MobileCodeUI",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
