# Release file map

[Root index](../FILE-MAP.md)

## Build and release scripts (scripts/)
- `deps.sh`, `package-xcframework.sh` - `deps-0.3.0` static arm64 FFmpeg, zimg and libass, filter and SUP symbol checks, `PsychoFrameDeps.xcframework`
- `placebo-deps.sh`, `package-placebo-xcframework.sh` - Local SDK extraction and separate native framework
- `prepare-release-manifest.sh` - Pins `.binaryTarget` URL and checksum for new or reused assets (see `docs/RELEASING.md`)
- `upstream-triage.sh` - Monthly `sdusteric/reel` triage and the merge gate commands
- `package-harness-app.sh` - Builds `build/PsychoFrameHarness.app` (Info.plist, `.icns`, ad-hoc seal)
- `check.sh`, `accept.sh`, `bundle.sh`, `release.sh`, `shots.sh` - Upstream Reel app gates. Skip these scripts for Psycho Frame

## CI (.github/workflows/)
- `build-deps-xcframework.yml` - Manual GPL and LGPL builds, artifact checks and optional `deps-X.Y.Z` publication. Separate SwiftPM tagging in `docs/RELEASING.md`
