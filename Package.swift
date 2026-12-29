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
    dependencies: [
        // Automatic updates of the packaged app.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1")
    ],
    targets: [
        .target(
            name: "WeChatExporterCore",
            dependencies: [],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        // Rules, delivery and replies. Depends on the reader, never the other way round.
        .target(
            name: "WeChatAutomation",
            dependencies: ["WeChatExporterCore"],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "WeChatGroupExporter",
            dependencies: ["WeChatExporterCore", "WeChatAutomation", .product(name: "Sparkle", package: "Sparkle")],
            swiftSettings: [
                .unsafeFlags(["-parse-as-library"])
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
        ),
        .testTarget(
            name: "WeChatExporterCoreTests",
            dependencies: ["WeChatExporterCore"]
        ),
        .testTarget(
            name: "WeChatAutomationTests",
            dependencies: ["WeChatAutomation", "WeChatExporterCore"]
        )
    ]
)
