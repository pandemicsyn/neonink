// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NeonInk",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "NeonInkCore", targets: ["NeonInkCore"]),
        .executable(name: "NeonInk", targets: ["NeonInk"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
        .package(url: "https://github.com/getsentry/sentry-cocoa", exact: "9.37.1"),
        .package(
            url: "https://github.com/AnYuan/MarkdownKit",
            revision: "8f6d49f961d748b714085ccf014ef7955f88d040"
        )
    ],
    targets: [
        .target(
            name: "NeonInkCore",
            dependencies: [
                .product(name: "MarkdownKit", package: "MarkdownKit")
            ]
        ),
        .executableTarget(
            name: "NeonInk",
            dependencies: [
                "NeonInkCore",
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "SentrySPM", package: "sentry-cocoa"),
                .product(name: "MarkdownKit", package: "MarkdownKit")
            ],
            resources: [.copy("AppIcons")]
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
