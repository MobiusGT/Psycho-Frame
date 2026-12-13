<p align="center">
  <img src="assets/icon-light-512.png" alt="Psycho Frame light icon" width="256" height="256">
  <img src="assets/icon-dark-512.png" alt="Psycho Frame dark icon" width="256" height="256">
</p>
<h1 align="center">Psycho Frame</h1>

Psycho Frame is a Swift 6 package for embedding chromeless video playback and frame inspection in macOS 27+ apps on Apple Silicon (`arm64`). Forked from [sdusteric/reel](https://github.com/sdusteric/reel), it lets your app supply the controls and opt into inspection tools as needed.

## Screenshots

![Dark harness with a subtitled sunset, safe areas and the picture inspector](assets/screenshots/harness-main-dark.png)

*Check subtitle bounds against action and title safe areas.*

![Dark harness showing a magnified synthetic frame and raw software decoder settings](assets/screenshots/harness-inspect-dark.png)

*Inspect storage pixels at 2x zoom with nearest-neighbor scaling.*

## Key capabilities

- Embed the chromeless `PsychoFrameViewport` in SwiftUI or host it in AppKit. Playback clock updates stay isolated from parent view redraws.
- Use VideoToolbox or select `.forceSoftwareRaw` to preserve interlaced fields. Tap native, Metal-compatible YCbCr frames without copying.
- Navigate variable frame rate (VFR) video with exact rational presentation timestamps (PTS) and a packet and keyframe index built without decoding.
- Step through a GOP ring buffer capped by frame count and bytes, with a `<5 ms` target for cached steps.
- Compare two live `libass` scripts without reparsing. Load custom fonts, render vertical CJK text, measure subtitle bounds and keep SDR reference white over HDR video.
- Browse `VIDEO_TS` titles, chapters, angles and tracks, then export a title losslessly to Matroska (GPL build).

## Requirements and installation

Unsigned, open-source Swift Package for macOS 27+ on Apple Silicon only. Use Swift 6 language mode with Swift 6.4 or later.

For the `v0.1.0` release, add the package and product to your `Package.swift` manifest.

```swift
// Package dependencies
.package(url: "https://github.com/MobiusGT/Psycho-Frame.git", from: "0.1.0")

// Target dependencies
.product(name: "PsychoFrame", package: "Psycho-Frame")
```

Release tags pin a checksummed XCFramework. On the main branch, run `scripts/deps.sh` and then `scripts/package-xcframework.sh` to build it locally. See [Releasing](docs/RELEASING.md) and [Upstream sync](docs/UPSTREAM_SYNC.md).
See the [host integration guide](docs/INTEGRATION.md) for SwiftUI playback, subtitle QC and raw frame inspection.

## Verification harness

From the repository root with the local XCFramework in place, build the [standalone harness](Examples/PsychoFrameHarness/README.md) and choose a mode.

```sh
swift build --package-path Examples/PsychoFrameHarness
harness=Examples/PsychoFrameHarness/.build/debug/PsychoFrameHarness
"$harness"                         # Interactive inspector
"$harness" --self-test             # Synthetic fixtures
"$harness" --smoke-test "$MEDIA"   # Set MEDIA to a local video or DVD folder
```

Both test modes run silently. The self-test requires the GPL build, Metal, `ffmpeg` with libx264 and `mkvpropedit` on PATH.

## AI disclosure

OpenAI GPT-6.3 Astra and Google Gemini 4 Neon assisted with architecture, implementation and cross-review.

## Attribution and license

Psycho Frame builds on Eric Lee's [Reel](https://github.com/sdusteric/reel) under the [MIT license](LICENSE). The default static bundle is GPL-3.0-or-later and includes `libdvdread` and `libdvdnav`. The optional LGPL-2.1-or-later build omits DVD-Video support. See [third-party licenses](THIRD_PARTY_LICENSES.md).
