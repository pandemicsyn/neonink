// swift-tools-version: 6.2.3
import PackageDescription

let package = Package(
    name: "NeonInk",
    platforms: [.macOS("27.0"), .iOS("18.4")],
    products: [
        .executable(name: "NeonInkCLI", targets: ["NeonInkCLI"]),
        .library(name: "NeonInkDocuments", targets: ["NeonInkDocuments"]),
        .library(name: "NeonInkCore", targets: ["NeonInkCore"]),
        .library(name: "NeonInkRendering", targets: ["NeonInkRendering"]),
        .library(name: "NeonInkKit", targets: ["NeonInkKit"]),
        .library(name: "NeonInkMCP", targets: ["NeonInkMCP"]),
        .executable(name: "NeonInk", targets: ["NeonInk"])
    ],
    dependencies: [
        .package(path: "Packages/NoteAgent"),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.8", traits: []),
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.4.1"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "1.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1"),
        .package(url: "https://github.com/getsentry/sentry-cocoa", exact: "9.38.0"),
        .package(
            url: "https://github.com/AnYuan/MarkdownKit",
            revision: "8f6d49f961d748b714085ccf014ef7955f88d040"
        ),
        .package(url: "https://github.com/swiftlang/swift-cmark.git", exact: "0.9.0"),
        .package(url: "https://github.com/swiftlang/swift-markdown.git", exact: "0.8.0")
    ],
    targets: [
        .target(name: "NeonInkDocuments"),
        .target(name: "NeonInkLinks", dependencies: ["NeonInkDocuments"]),
        .target(name: "NeonInkDesktop", dependencies: ["NeonInkDocuments"], resources: [.embedInCode("MarkdownGuide.md")]),
        .executableTarget(name: "NeonInkCLI", dependencies: ["NeonInkLinks", "NeonInkDesktop"]),
        .target(
            name: "NeonInkCore",
            dependencies: [
                "NeonInkDocuments",
                .product(name: "cmark-gfm", package: "swift-cmark"),
                .product(name: "cmark-gfm-extensions", package: "swift-cmark"),
                .product(name: "Yams", package: "Yams"),
                .product(name: "MarkdownKit", package: "MarkdownKit"),
                .product(name: "Markdown", package: "swift-markdown")
            ]
        ),
        .target(
            name: "NeonInkRendering",
            dependencies: [
                "NeonInkLinks",
                "NeonInkCore",
                .product(name: "MarkdownKit", package: "MarkdownKit"),
                .product(name: "Markdown", package: "swift-markdown")
            ]
        ),
        .target(
            name: "NeonInkMCP",
            dependencies: [
                "NeonInkDesktop",
                "NeonInkCore",
                "NeonInkKit",
                "NeonInkLinks",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio")
            ]
        ),
        .target(name: "NeonInkKit", dependencies: ["NeonInkCore"]),
        .testTarget(
            name: "NeonInkKitTests",
            dependencies: ["NeonInkKit", "NeonInkCore", .product(name: "Markdown", package: "swift-markdown")]
        ),
        .target(
            name: "FieldNotesResources",
            path: "demo",
            exclude: ["Journal", "Studio", "README.md", "launch", "media", "prepare-review"],
            resources: [.copy("Field Notes")]
        ),
        .executableTarget(
            name: "NeonInk",
            dependencies: [
                .product(name: "NoteAgent", package: "NoteAgent"),
                "FieldNotesResources",
                "NeonInkDesktop",
                "NeonInkLinks",
                "NeonInkCore",
                "NeonInkKit",
                "NeonInkMCP",
                "NeonInkRendering",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "SentrySPM", package: "sentry-cocoa"),
                .product(name: "MarkdownKit", package: "MarkdownKit")
            ],
            resources: [.copy("AgentIcons"), .copy("AppIcons"), .copy("Welcome")]
        ),
        .testTarget(
            name: "NeonInkTests",
            dependencies: [
                "NeonInkDesktop",
                "NeonInkLinks",
                .product(name: "MCP", package: "swift-sdk"),
                "NeonInkCore",
                "NeonInkMCP",
                "NeonInkRendering",
                .product(name: "MarkdownKit", package: "MarkdownKit")
            ]
        ),
        .testTarget(
            name: "NeonInkAppTests",
            dependencies: [
                "NeonInkDesktop",
                .product(name: "MCP", package: "swift-sdk"),
                "NeonInkLinks",
                "NeonInk",
                "NeonInkCLI",
                "NeonInkCore",
                "NeonInkKit",
                "NeonInkMCP",
                "NeonInkRendering",
                .product(name: "MarkdownKit", package: "MarkdownKit")
            ]
        )
    ]
)
