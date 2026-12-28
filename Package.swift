// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Swift-Git",
    // Same floors as Swift-Content-Engine.
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "Git", targets: ["Git"])],
    targets: [
        // zlib ships with every Apple platform and Linux distribution. The name is unique in a whole package graph.
        .systemLibrary(name: "CGitZlib", providers: [.apt(["zlib1g-dev"])]),
        .target(name: "Git", dependencies: ["CGitZlib"]),
        .testTarget(name: "GitTests", dependencies: ["Git"], resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v6]
)
