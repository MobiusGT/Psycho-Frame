# Releasing Psycho Frame

The dependency release (`deps-X.Y.Z`) owns the native ZIP and checksum. The
SwiftPM tag (`vX.Y.Z`) points to a child of the reviewed source revision with
only the release tuple in `Package.swift` changed. Keep `release = nil` on
`main`. Publish and verify the assets before exposing a tag that uses them.

## New native dependencies

Use **Build PsychoFrameDeps** in GitHub Actions on the reviewed revision.
The arm64 xcode-27 runner needs Swift 6.4, Python 3 and Homebrew. The publishing
job needs permission to write releases and create tags.

1. Choose the flavor. An empty `release_tag` builds and checks the XCFramework
   and uploads workflow artifacts only. Use this for a dry run or to stage
   a ZIP and its matching `.sha256` for separate publication.
2. For the combined workflow, enter a fresh dependency tag such as
   `deps-0.3.0` for the zimg, libavfilter and SUP baseline. The workflow checks
   the bridge, symbols and checksum, publishes the assets on the dependency
   release, then pushes the matching SwiftPM tag (`v0.3.0`). A nonempty input
   requests both stages. It can add assets to a published release only if the
   names are free.
3. To publish in separate stages, upload the two files from the artifact-only
   run to a dedicated `deps-X.Y.Z` release at the reviewed revision. Keep the
   original file names. Once the release is public, follow the tag-only steps
   below. If publication stopped after uploading the assets, verify those
   assets and resume at the same step. Never replace assets or move tags.

## Tag-only release using published dependencies

A source-only update can reuse a compatible dependency pin. For example,
`v0.2.0` used `deps-0.1.0`. The new SwiftPM version and the dependency tag
can differ. Check that the published archive includes every required native
symbol and header. The 0.3.0 filter tests require the newer native baseline.

Start from a clean detached checkout of the reviewed revision. Download the
published ZIP and checksum, then generate the manifest outside the checkout.
The helper reads the root manifest or an optional fourth argument naming a copy.

~~~sh
set -eu
out=$(mktemp -d)
deps=deps-0.3.0
flavor=gpl
zip="PsychoFrameDeps-$flavor.xcframework.zip"
gh release download "$deps" --pattern "$zip" --pattern "$zip.sha256" --dir "$out"
(cd "$out" && shasum -a 256 -c "$zip.sha256")
checksum=$(swift package compute-checksum "$out/$zip")
scripts/prepare-release-manifest.sh "$deps" "$flavor" "$checksum" > "$out/Package.swift"
swift package --package-path "$out" dump-package
~~~

Verify the URL, flavor and checksum in the dump. Copy the generated manifest
over the checkout's `Package.swift` and review the one-line diff. Commit only
that file on detached HEAD, create a fresh annotated SwiftPM version tag on
the child commit and push only that tag. Return to `main` and confirm the
local vendor path is still active. No native rebuild is needed for this path.

## Downstream apps

Each host adds the package and links the library in its own manifest.
For the current stable release, use the following dependency. Once `v0.3.0`
is published, hosts requiring the new native baseline should use `from: "0.3.0"`.

~~~swift
.package(url: "https://github.com/MobiusGT/Psycho-Frame.git", from: "0.2.0")
// In the consuming target's dependencies
.product(name: "PsychoFrame", package: "Psycho-Frame")
~~~

Run **Update Package** in Xcode or run **swift package update psycho-frame** in
each app when ready. Commit each app's resolved version independently. SwiftPM
downloads and verifies the pinned archive without a local FFmpeg build.
