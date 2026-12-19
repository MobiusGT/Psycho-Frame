// swift-tools-version: 6.4
import PackageDescription

// Publish the ZIP on an existing dependency release first. Before tagging the Swift package,
// set release to ("deps-1.2.3", "gpl", "<SwiftPM checksum from the uploaded .sha256 file>").
// Use the asset's actual release tag and flavor. Keep nil for local XCFramework builds.
let release: (tag: String, flavor: String, checksum: String)? = nil
let deps: Target
if let release {
    let base = "https://github.com/MobiusGT/Psycho-Frame/releases/download/\(release.tag)"
    deps = .binaryTarget(
        name: "PsychoFrameDeps",
        url: "\(base)/PsychoFrameDeps-\(release.flavor).xcframework.zip",
        checksum: release.checksum
    )
} else {
    deps = .binaryTarget(name: "PsychoFrameDeps", path: "vendor/PsychoFrameDeps.xcframework")
}

// Independent artifact for the local spike. Never add this to the playback graph.
let placeboRelease: (tag: String, checksum: String)? = nil
let placeboDeps: Target
if let placeboRelease {
    let base = "https://github.com/MobiusGT/Psycho-Frame/releases/download/\(placeboRelease.tag)"
    placeboDeps = .binaryTarget(
        name: "PsychoFramePlaceboDeps",
        url: "\(base)/PsychoFramePlaceboDeps.xcframework.zip",
        checksum: placeboRelease.checksum
    )
} else {
    placeboDeps = .binaryTarget(name: "PsychoFramePlaceboDeps", path: "vendor/PsychoFramePlaceboDeps.xcframework")
}

let package = Package(
    name: "PsychoFrame",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "PsychoFramePlacebo", targets: ["PsychoFramePlacebo"]),
        .library(name: "PsychoFrame", targets: ["PsychoFrame"]),
        .library(name: "ReelCore", targets: ["ReelCore"]),
        .library(name: "ReelEngine", targets: ["ReelEngine"]),
    ],
    targets: [
        deps,
        placeboDeps,
        .target(name: "CPsychoFramePlacebo", dependencies: ["PsychoFramePlaceboDeps"]),
        .target(name: "PsychoFramePlacebo", dependencies: ["CPsychoFramePlacebo"]),
        .testTarget(name: "PsychoFramePlaceboTests", dependencies: ["PsychoFramePlacebo"]),
        .target(name: "ReelCore"),
        // Objective-C exception guards for AVFoundation (Swift cannot catch NSException).
        .target(name: "ReelObjCSupport"),
        // Test doubles that raise, linked by tests only.
        .target(name: "ReelObjCTestSupport"),
        .target(
            name: "ReelEngine",
            dependencies: ["PsychoFrameDeps", "ReelCore", "ReelObjCSupport"],
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedLibrary("bz2"),
                .linkedLibrary("iconv"),
                .linkedLibrary("c++"), // harfbuzz is C++
                .linkedFramework("VideoToolbox"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreServices"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Security"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Metal"),
                .linkedFramework("IOSurface"),
                .linkedFramework("AppKit"),
            ]
        ),
        .target(
            name: "PsychoFrame",
            dependencies: ["ReelCore", "ReelEngine", "PsychoFrameDeps"]
        ),
        // Local headless verification harness (not exported as a SwiftPM product).
        .executableTarget(name: "reelctl", dependencies: ["ReelEngine", "ReelCore", "PsychoFrameDeps"]),
        .testTarget(name: "ReelCoreTests", dependencies: ["ReelCore"]),
        .testTarget(name: "PsychoFrameTests", dependencies: ["PsychoFrame", "ReelEngine", "ReelCore"]),
        .testTarget(
            name: "ReelEngineTests",
            dependencies: ["ReelEngine", "ReelCore", "PsychoFrameDeps", "ReelObjCSupport", "ReelObjCTestSupport"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
