# Releasing Psycho Frame

From the reviewed revision in GitHub Actions, run **Build PsychoFrameDeps** once.
Select **gpl** for v1 and enter **deps-0.1.0** in the release_tag field to publish
**v0.1.0**. Use a fresh version for each release. Leave the field empty for a
build-only artifact. The arm64 xcode-27 runner needs Swift 6.4, Python 3 and
Homebrew. The publishing job needs permission to write releases and create tags.

The workflow builds the static XCFramework including the CReelDeps DVD bridge,
checks the header, symbols and SwiftPM checksum, then publishes the ZIP and its
.sha256 file on the dedicated dependency release. It can use an existing published
dependency release with free asset names. The SwiftPM tag points to a child commit
with only the release tuple pinned. Main keeps the local vendor path. Existing
assets and version tags are never overwritten. After a partial publish, inspect
the release and use a fresh version if the asset names are occupied.

For a local dry run, redirect the validated manifest to a temporary directory.
The helper reads the root manifest or an optional fourth argument naming a copy.

~~~sh
out=$(mktemp -d)
zip=vendor/PsychoFrameDeps-gpl.xcframework.zip
scripts/prepare-release-manifest.sh deps-0.1.0 gpl "$(swift package compute-checksum "$zip")" > "$out/Package.swift"
swift package --package-path "$out" dump-package
~~~

## Downstream apps

Multi Lock-on System, Variable Phase Shift and future hosts each add the package
and link its library in their own manifest.

~~~swift
.package(url: "https://github.com/MobiusGT/Psycho-Frame.git", from: "0.1.0")
// In the consuming target's dependencies
.product(name: "PsychoFrame", package: "Psycho-Frame")
~~~

Run **Update Package** in Xcode or run **swift package update psycho-frame** in
each app when ready. Commit each app's resolved version independently. SwiftPM
downloads and verifies the pinned archive without a local FFmpeg build.
