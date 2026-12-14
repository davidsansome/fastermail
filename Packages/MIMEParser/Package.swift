// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MIMEParser",
    platforms: [
        .iOS(.v26),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "MIMEParser",
            targets: ["MIMEParser"]
        ),
    ],
    targets: [
        .target(
            name: "MIMEParser",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "MIMEParserTests",
            dependencies: ["MIMEParser"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
