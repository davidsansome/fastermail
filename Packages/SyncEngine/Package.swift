// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SyncEngine",
    platforms: [
        .iOS(.v26),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "SyncEngine",
            targets: ["SyncEngine"]
        ),
    ],
    dependencies: [
        .package(path: "../JMAPClient"),
        .package(path: "../Storage"),
        .package(path: "../HTMLRendering"),
    ],
    targets: [
        .target(
            name: "SyncEngine",
            dependencies: [
                .product(name: "JMAPClient", package: "JMAPClient"),
                .product(name: "Storage", package: "Storage"),
                .product(name: "HTMLRendering", package: "HTMLRendering"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "SyncEngineTests",
            dependencies: [
                "SyncEngine",
                .product(name: "JMAPClient", package: "JMAPClient"),
                .product(name: "Storage", package: "Storage"),
                .product(name: "HTMLRendering", package: "HTMLRendering"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
