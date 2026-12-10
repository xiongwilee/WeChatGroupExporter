// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WeChatGroupExporter",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "WeChatExporterCore",
            targets: ["WeChatExporterCore"]
        ),
        .executable(
            name: "WeChatGroupExporter",
            targets: ["WeChatGroupExporter"]
        )
    ],
    targets: [
        .target(
            name: "WeChatExporterCore",
            dependencies: [],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "WeChatGroupExporter",
            dependencies: ["WeChatExporterCore"],
            swiftSettings: [
                .unsafeFlags(["-parse-as-library"])
            ]
        ),
        .testTarget(
            name: "WeChatExporterCoreTests",
            dependencies: ["WeChatExporterCore"]
        )
    ]
)
