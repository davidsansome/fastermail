// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "HTMLRendering",
    platforms: [
        .iOS(.v26),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "HTMLRendering",
            targets: ["HTMLRendering"]
        ),
    ],
    targets: [
        .target(
            name: "HTMLRendering",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "HTMLRenderingTests",
            dependencies: ["HTMLRendering"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
