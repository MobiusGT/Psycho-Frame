// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "PsychoFrameHarness",
    platforms: [.macOS(.v27)],
    dependencies: [.package(name: "PsychoFrame", path: "../..")],
    targets: [
        .executableTarget(
            name: "PsychoFrameHarness",
            dependencies: [.product(name: "PsychoFrame", package: "PsychoFrame")]
        )
    ],
    swiftLanguageModes: [.v6]
)
