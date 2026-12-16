<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/icon-dark-512.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/icon-light-512.png">
    <img src="assets/icon-dark-512.png" alt="Psycho Frame icon" width="256" height="256">
  </picture>
</p>

<h1 align="center">Psycho Frame</h1>

<p align="center">
  <strong>Chromeless macOS video playback, subtitle rendering, and frame-inspection engine for Swift 6 apps.</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/release-v0.1.0-blue" alt="Release v0.1.0">
  <img src="https://img.shields.io/badge/macOS-27%2B%20(arm64)-black" alt="macOS 27+ Apple Silicon">
  <img src="https://img.shields.io/badge/Swift-6.4%2B%20(Swift%206%20mode)-orange" alt="Swift 6.4+">
  <img src="https://img.shields.io/badge/license-GPL--3.0--or--later%20%2F%20MIT-green" alt="License">
</p>

Psycho Frame is an embeddable Swift Package designed to drop directly into native macOS apps that want full control over their own UI. Forked from [sdusteric/reel](https://github.com/sdusteric/reel), it renders only video and subtitles with zero built-in chrome, system media hijacking, or Picture-in-Picture hooks, while letting host apps opt into frame-accurate inspection, live subtitle authoring, and physical-media tools with zero overhead when unused.

---

## Capabilities

- **Chromeless Embedding & Isolation:** Mount `PsychoFrameViewport` in SwiftUI or AppKit with pixel-aligned `videoContentRect` reporting and a leaf-observable `PlaybackClock` that keeps 60 Hz ticks out of parent view redraws. Each `PsychoFrameController` runs fully isolated with zero writes to disk caches.
- **Hardware & Raw Software Video Pipeline:** Decode via VideoToolbox or switch to `.forceSoftwareRaw` to preserve interlaced fields and telecine cadence (`repeatPict`, `fieldOrder`, `pictureType`). Tap zero-copy, `IOSurface`-backed Metal YCbCr frames (`TappedVideoFrame`), toggle GPU deinterlacing (`DeinterlaceMode`), override colorimetry live, and step through a RAM-capped GOP ring buffer targeting `<5 ms` cached steps.
- **Exact Geometry & High-Bitrate Playback:** Supports `mpv`-parity Matroska `PixelCrop*` display geometry without stretching, `.rawCoded` vs. `.containerCrop`, `.displayDAR` vs. `.storagePAR`, `.nearest` vs. `.linear` scaling, zoom/pan transforms, and single-context opens with 256 KiB coalescing I/O for near-instant playback of large remuxes over SMB shares.
- **HDR Output Control (v0.2.0):** HDR10 and HLG video keeps native EDR headroom by default. Set `hdrOutputEnabled = false` to tone-map it into SDR live, while playing or paused, without clipping highlights. Subtitles stay anchored to SDR reference white, SDR sources are unaffected, and hardware decode, `.forceSoftwareRaw` and `ColorOverride` work the same in both modes.
- **Isolated Subtitles & Live `libass`:** Per-instance `libass` with dual-slot in-memory script hot reload, header-only MKV font extraction plus custom font registration, rendered bounding boxes for safe-area and collision overlays, and BT.2408 SDR reference white anchoring over HDR10/HLG video. Defaults to `embeddedSubtitlePolicy = .off` so host apps remain in explicit API control (`.respectDefaultFlags` and `.forcedOnly` available). Supports ASS/SSA, SRT, WebVTT, MP4 `mov_text`, Blu-ray PGS, and DVD VobSub.
- **Broad Codec & Disc Support:** Ships with FFmpeg 9.1, `dav1d`, `libass`, archival/intermediate decoders (`ffv1`, `utvideo`, `prores`, `vc1`), and full PCM/LPCM audio (16/24/32-bit, stereo through 7.1). The GPL build adds `VIDEO_TS` folders, UDF `.iso` disc images, paired `.BUP`/`.IFO`/`.VOB` selection, multi-pack VobSub SPU reassembly, and lossless Matroska stream-copy title export (plus optional user-installed `libdvdcss` path configuration).
- **Blu-ray `BDMV` Playlists (v0.2.0):** Decrypted `BDMV` folders, disc roots, and single `.mpls` playlists play as one seamless timeline across PlayItems, with angle selection and seeks, frame steps, and packet indexing across clip boundaries. Playlists export losslessly to `.mkv` with chapters, every audio stream, PGS subtitles, and LPCM rewrapped as PCM. Works in both build flavors.
- **Off-Clock Tools & Multi-Player Sync:** Stateless async utilities in `PsychoFrameTools` for probing, zero-decode presentation-ordered packet indexing (VFR-aware), per-track waveform peak extraction, keyframe thumbnail strips, subtitled frame captures, lossless clip export, and DVD cataloging/export. Also supports A-B looping with pre-roll, frame-step audio bursts, offset external audio attachment, and PTS-driven leader/follower comparison sync.

## Preview (Verification Harness)

The screenshots below show the standalone verification harness exercising `PsychoFrameViewport` inside a host window:

![Dark harness with a subtitled sunset, safe areas and the picture inspector](assets/screenshots/harness-main-dark.png)
*Subtitle bounding-box verification against action and title safe areas.*

![Dark harness showing a magnified synthetic frame and raw software decoder settings](assets/screenshots/harness-inspect-dark.png)
*Magnified storage-pixel inspection at 2x zoom with nearest-neighbor scaling and raw software decode.*

## Requirements

- **Platform:** macOS 27.0+ on Apple Silicon (`arm64` only)
- **Toolchain:** Swift 6.4+ in Swift 6 language mode

## Installation

Add Psycho Frame to your host app's `Package.swift`. Release tags pin a prebuilt, SHA-256 verified `XCFramework` from GitHub Releases, so downstream apps do not need a local FFmpeg build.

```swift
// Package dependencies
.package(url: "https://github.com/MobiusGT/Psycho-Frame.git", from: "0.1.0")

// Target dependencies
.product(name: "PsychoFrame", package: "Psycho-Frame")
```

`v0.1.0` is the current release. Features marked v0.2.0 are on `main` and ship with the next tag. To try them earlier, add a local `main` checkout with its XCFramework built (see below) as a path dependency.

### Minimal SwiftUI Embed

```swift
import SwiftUI
import PsychoFrame

struct PlayerView: View {
    let url: URL
    @State private var controller = PsychoFrameController(configuration: .default)

    var body: some View {
        PsychoFrameViewport(controller: controller, onVideoRectChange: nil)
            .task(id: url) {
                try? await controller.open(.file(url))
                await controller.play()
            }
            .onDisappear {
                Task { await controller.teardown() }
            }
    }
}
```

See the [Host Integration Guide](docs/INTEGRATION.md) for the full capability matrix, SwiftUI scrubber isolation, subtitle authoring recipes, zero-copy Metal YCbCr binding, DVD and Blu-ray selection, the HDR output toggle, and off-clock tool signatures.

### Local Checkout (Development on `main`)

The `main` branch points `Package.swift` at a local gitignored `vendor/PsychoFrameDeps.xcframework`. To build it locally (requires Xcode 27, Python 3, and Homebrew build tools `meson`, `ninja`, `nasm`, `pkg-config`, and `make` on `PATH`):

```sh
scripts/deps.sh
scripts/package-xcframework.sh
```

Set `PSYCHOFRAME_FLAVOR=lgpl` before running both scripts to build the LGPL bundle without DVD-Video support.

## Verification Harness

With the local XCFramework built, package the standalone harness as an ad-hoc signed app (excluded from the library manifest and intended for testing and inspection only):

```sh
scripts/package-harness-app.sh            # release build into build/PsychoFrameHarness.app
scripts/package-harness-app.sh --debug    # faster debug build, same bundle path
harness=build/PsychoFrameHarness.app/Contents/MacOS/PsychoFrameHarness

"$harness" --self-test                    # Headless synthetic verification suite
"$harness" --smoke-test "$MEDIA"          # Headless check against a file, DVD or Blu-ray source
"$harness" --snapshot "$DIR"              # Offscreen PNGs of each inspector tab
```

Open `build/PsychoFrameHarness.app` from Finder for the interactive inspection window; it accepts media, `VIDEO_TS`, `BDMV` and subtitle drops. `swift build --package-path Examples/PsychoFrameHarness` builds the same executable without the bundle. `--self-test` runs silently and requires the GPL build, Metal, `ffmpeg` (with `libx264`), and `mkvpropedit` on `PATH`. See [Examples/PsychoFrameHarness/README.md](Examples/PsychoFrameHarness/README.md) for details.

## Documentation

| Guide | Purpose |
| --- | --- |
| [Integration Guide](docs/INTEGRATION.md) | Host-app setup, 19-case capability matrix, Metal YCbCr binding, subtitle QC, HDR output, and off-clock tools |
| API Reference (DocC) | `Sources/PsychoFrame/PsychoFrame.docc`: open the package in Xcode and choose Product > Build Documentation |
| [Architecture](docs/ARCHITECTURE.md) | Additive fork design, module boundaries, and upstream seam strategy |
| [Releasing](docs/RELEASING.md) | Building and publishing pinned `XCFramework` releases and SwiftPM tags |
| [Upstream Sync](docs/UPSTREAM_SYNC.md) | Tracking and triaging patches from `sdusteric/reel` |
| [Third-Party Licenses](THIRD_PARTY_LICENSES.md) | Complete dependency versions, licenses, and notice attributions |

## AI Disclosure

OpenAI GPT-6.3 Astra, Google Gemini 4 Neon, and Anthropic Claude Opus 5.5 assisted with architecture, implementation, and cross-review.

## Attribution

Psycho Frame builds on Eric Lee's [Reel](https://github.com/sdusteric/reel). Bundled static media dependencies include FFmpeg, `libass`, `dav1d`, `freetype`, `fribidi`, `harfbuzz`, and (in GPL builds) `libdvdread` and `libdvdnav`.

## License

The Psycho Frame Swift source code is licensed under the [MIT license](LICENSE). The default static dependency bundle distributed with `v0.1.0` is **GPL-3.0-or-later** (enabling `libdvdread` and `libdvdnav`). An optional **LGPL-2.1-or-later** build omits DVD-Video support (Blu-ray `BDMV` playback stays available). See [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for full third-party license terms and notices.
