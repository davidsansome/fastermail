// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "JMAPClient",
    platforms: [
        .iOS(.v26),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "JMAPClient",
            targets: ["JMAPClient"]
        ),
    ],
    targets: [
        .target(
            name: "JMAPClient",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "JMAPClientTests",
            dependencies: ["JMAPClient"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
