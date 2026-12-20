# Releasing Psycho Frame

The dependency release (`deps-X.Y.Z`) owns the native ZIP and checksum. The
SwiftPM tag (`vX.Y.Z`) points to a child commit of the reviewed source revision
with only the release tuple in `Package.swift` changed. Keep `release = nil` on
`main`. Publish and verify the native assets before exposing a SwiftPM tag that
pins them.

## 1. Publish native dependencies (`deps-0.4.0`)

Use **Build PsychoFrameDeps** (`.github/workflows/build-deps-xcframework.yml`)
via manual `workflow_dispatch` in GitHub Actions on the reviewed `main`
revision. The `xcode-27` arm64 runner builds with Swift 6.4, Python 3 and
Homebrew build tools (`meson`, `ninja`, `nasm`, `pkgconf`, `autoconf`,
`automake`, `libtool`). The publishing job needs `contents: write` permission to
create the dependency release and tag.

1. Set `flavor` to `all` (default) to build both GPL and LGPL archives, or
   select `gpl` or `lgpl` for one archive. Leave `release_tag` empty for
   workflow artifacts only. Each build verifies `CReelDeps.h`, bridge and filter
   symbols, bundled `Licenses/`, and the SwiftPM checksum.
2. To publish, set `release_tag` to `deps-0.4.0` (packaging FFmpeg 9.1,
   `libzimg` v3.0.6, the audited `libavfilter` allowlist, and standalone `sup`
   demuxing). After all selected builds succeed, the workflow rechecks the
   SHA-256 files and publishes `PsychoFrameDeps-gpl.xcframework.zip`,
   `PsychoFrameDeps-lgpl.xcframework.zip`, and both `.sha256` files to
   `deps-0.4.0`. An existing published release accepts new asset names only;
   never replace assets or move tags.
3. Download both published archives, verify their checksums (`shasum -a 256 -c`
   and `swift package compute-checksum`), and inspect `Licenses/` inside each
   `XCFramework` before tagging the Swift package. The workflow leaves
   `Package.swift` and library version tags unchanged.

## 2. Pin manifest on a temporary release branch and tag `v0.4.2`

A source-only update can reuse an already-published compatible dependency pin
(for example, `v0.4.2` reuses `deps-0.4.0`, and `v0.2.0` reused `deps-0.1.0`).
The `v0.4.x` line requires the `deps-0.4.0` native baseline (`libzimg` v3.0.6,
`libavfilter`, and standalone `sup` demuxing).

Start from a clean temporary branch created from the reviewed `main` commit
(such as `release-v0.4.2`). Download the published GPL ZIP and checksum, verify
both, and generate the pinned manifest with `scripts/prepare-release-manifest.sh`:

~~~sh
set -eu
out=$(mktemp -d)
deps=deps-0.4.0
flavor=gpl
zip="PsychoFrameDeps-$flavor.xcframework.zip"
gh release download "$deps" --pattern "$zip" --pattern "$zip.sha256" --dir "$out"
(cd "$out" && shasum -a 256 -c "$zip.sha256")
checksum=$(swift package compute-checksum "$out/$zip")
scripts/prepare-release-manifest.sh "$deps" "$flavor" "$checksum" > "$out/Package.swift"
swift package --package-path "$out" dump-package
~~~

1. Verify the URL, flavor, checksum, 3 library products, zero external
   dependencies, and zero `unsafeFlags` in the dump.
2. Copy `"$out/Package.swift"` over `Package.swift` on `release-v0.4.2`, confirm
   `git diff main -- Package.swift` changes only the `let release` tuple, and
   commit only `Package.swift` on `release-v0.4.2`.
3. Validate from a fresh temporary core-only SwiftPM consumer package pointing
   at the pinned manifest (or pushed `release-v0.4.2` branch) so SwiftPM
   downloads and verifies the remote `deps-0.4.0` archive and builds cleanly
   without a local `vendor/` checkout.
4. Push `release-v0.4.2` and publish the `v0.4.2` release in the GitHub web UI
   targeting `release-v0.4.2` (which creates the `v0.4.2` tag on the pinned
   commit).
5. Delete the temporary `release-v0.4.2` branch locally and on `origin`, return
   to `main`, and confirm `Package.swift` still keeps `release = nil` for local
   development.

## Downstream apps

Each host adds the package and links the `PsychoFrame` library in its own
manifest:

~~~swift
.package(url: "https://github.com/MobiusGT/Psycho-Frame.git", from: "0.4.2")
// In the consuming target's dependencies
.product(name: "PsychoFrame", package: "Psycho-Frame")
~~~

Run **Update Package** in Xcode or run `swift package update psycho-frame` in
each host app when ready. Commit each app's resolved version independently.
SwiftPM downloads and verifies the pinned `deps-0.4.0` archive without a local
FFmpeg build.
