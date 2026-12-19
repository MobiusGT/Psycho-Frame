// swift-tools-version: 6.4
import PackageDescription

// Testing and inspection harness only (not a general-purpose media player). The root package
// stays library-only; scripts/package-harness-app.sh wraps this executable in a .app bundle.
let package = Package(
    name: "PsychoFrameHarness",
    platforms: [.macOS(.v27)],
    dependencies: [.package(name: "PsychoFrame", path: "../..")],
    targets: [
        .executableTarget(
            name: "PsychoFrameHarness",
            dependencies: [
                .product(name: "PsychoFrame", package: "PsychoFrame"),
                .product(name: "PsychoFramePlacebo", package: "PsychoFrame"),
                // ExternalSubtitleLoader decodes dropped .srt, .vtt and .ass sidecars.
                .product(name: "ReelEngine", package: "PsychoFrame"),
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
