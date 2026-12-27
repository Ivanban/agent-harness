// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "agent-harness",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .executable(name: "harness", targets: ["HarnessCLI"]),
        .executable(name: "harness-ios", targets: ["HarnessIOSCLI"]),
        .executable(name: "harness-web", targets: ["HarnessWebCLI"]),
        .executable(name: "harness-android", targets: ["HarnessAndroidCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "600.0.1"..<"605.0.0"),
    ],
    targets: [
        .target(
            name: "HarnessCore",
            dependencies: []
        ),
        .executableTarget(
            name: "HarnessCLI",
            dependencies: [
                "HarnessCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .target(
            name: "IOSKit",
            dependencies: [
                "HarnessCore",
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
            ]
        ),
        .executableTarget(
            name: "HarnessIOSCLI",
            dependencies: [
                "IOSKit",
                "HarnessCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .target(
            name: "StackGuardsKit",
            dependencies: [
                "HarnessCore",
            ]
        ),
        .executableTarget(
            name: "HarnessWebCLI",
            dependencies: [
                "StackGuardsKit",
                "HarnessCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "HarnessAndroidCLI",
            dependencies: [
                "StackGuardsKit",
                "HarnessCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(
            name: "HarnessCoreTests",
            dependencies: ["HarnessCore"]
        ),
        .testTarget(
            name: "IOSKitTests",
            dependencies: ["IOSKit", "HarnessCore"]
        ),
        .testTarget(
            name: "StackGuardsTests",
            dependencies: ["StackGuardsKit", "HarnessCore"]
        ),
    ]
)
