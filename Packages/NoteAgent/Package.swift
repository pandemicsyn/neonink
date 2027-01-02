// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NoteAgent",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "NoteAgent", targets: ["NoteAgent"])],
    targets: [
        .target(name: "NoteAgent"),
        .testTarget(name: "NoteAgentTests", dependencies: ["NoteAgent"])
    ]
)
