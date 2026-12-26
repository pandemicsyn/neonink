// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LivePreview",
    platforms: [.macOS("27.0")],
    dependencies: [.package(name: "NeonInk", path: "../..")],
    targets: [
        .executableTarget(
            name: "LivePreview",
            dependencies: [
                .product(name: "NeonInkCore", package: "NeonInk"),
                .product(name: "NeonInkRendering", package: "NeonInk")
            ],
            path: ".",
            exclude: ["README.md", "run", "bench.py", "bench_tables.py"]
        )
    ]
)
