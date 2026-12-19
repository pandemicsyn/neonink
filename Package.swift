// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NeonInk",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "NeonInkCore", targets: ["NeonInkCore"]),
        .executable(name: "NeonInk", targets: ["NeonInk"]),
        .executable(name: "neonink-mcp", targets: ["neonink-mcp"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
        .package(
            url: "https://github.com/AnYuan/MarkdownKit",
            revision: "8f6d49f961d748b714085ccf014ef7955f88d040"
        ),
        .package(url: "https://github.com/swiftlang/swift-markdown.git", exact: "0.8.0")
    ],
    targets: [
        .target(
            name: "NeonInkCore",
            dependencies: [
                .product(name: "MarkdownKit", package: "MarkdownKit"),
                .product(name: "Markdown", package: "swift-markdown")
            ]
        ),
        .executableTarget(
            name: "NeonInk",
            dependencies: [
                "NeonInkCore",
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "MarkdownKit", package: "MarkdownKit")
            ],
            resources: [.copy("AppIcons")]
        ),
        .executableTarget(
            name: "neonink-mcp",
            dependencies: [
                "NeonInkCore"
            ]
        ),
        .testTarget(
            name: "NeonInkTests",
            dependencies: [
                "NeonInkCore",
                .product(name: "MarkdownKit", package: "MarkdownKit")
            ]
        ),
        .testTarget(
            name: "NeonInkAppTests",
            dependencies: [
                "NeonInk",
                "NeonInkCore",
                .product(name: "MarkdownKit", package: "MarkdownKit")
            ]
        )
    ]
)
