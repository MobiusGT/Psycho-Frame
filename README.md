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
  <img src="https://img.shields.io/badge/release-v0.4.1-blue" alt="Release v0.4.1">
  <img src="https://img.shields.io/badge/macOS-27%2B%20(arm64)-black" alt="macOS 27+ Apple Silicon">
  <img src="https://img.shields.io/badge/Swift-6.4%2B%20(Swift%206%20mode)-orange" alt="Swift 6.4+">
  <img src="https://img.shields.io/badge/license-GPL--3.0--or--later%20%2F%20MIT-green" alt="License">
</p>

Psycho Frame is an embeddable Swift package for macOS. It renders video and subtitles while your app owns the controls, menus, and window. System media controls and Picture-in-Picture stay off by default.

## Capabilities

- **Playback, geometry, and HDR output**<br>
  Embed `PsychoFrameViewport` in SwiftUI or AppKit, read `PlaybackClock` in a leaf view, and control crop, aspect ratio, scaling, zoom, and pan. HDR10 and HLG render in EDR by default, with live `hdrOutputEnabled` SDR tone-mapping toggle while playing or paused.
- **Color, HDR metadata, and still imaging**<br>
  Inspect and override full 6-field color metadata plus HDR10+ and Dolby Vision RPU/L1/L5 side data, sample display-referred HDR luminance in nits, decode bounded still images (PNG, JPEG, HEIF, AVIF, ICC, EXIF, HDR gain maps), and export pure-Swift PNG Third Edition HDR stills (`cICP`, `mDCV`, `cLLI`).
- **Frame inspection, transforms, and video scopes**<br>
  Choose VideoToolbox hardware decode, raw interlaced software decode, or hybrid `.hardwarePlayRawPause` refinement. Run 10-bit-safe off-clock `SourceTransform` pipelines (`bwdif`, split high-depth IVTC, `libzimg` scaling) and batched `FrameExtractor` jobs, step through a memory-capped GOP ring buffer, bind zero-copy YCbCr and dual-source Metal textures, and compute opt-in Metal `.videoScopes` (pixel probe, false-color heatmap, waveform, RGB parade, vectorscope, histogram).
- **Comparison, alignment, and QC scanners**<br>
  Drive synchronized A/B playback and atomic reference stepping, measure chroma-aware PSNR, SSIM, and ROI deltas, and solve piecewise offsets and drift with hybrid Sushi-style auto-alignment. Persist zlib/SHA-256 packet indexes (`PacketIndexCache`), scan container/decode media integrity, track HDR metadata timelines, detect black/duplicate and frame-difference spans, and render frame-accurate contact sheets.
- **Audio extraction and QC**<br>
  Extract exact-PTS PCM buffers and streams (`extractPCM`, `streamPCM`, `extractAudioProbe`), active-track waveform peaks, bounded A-B loops, external audio sync, and EBU R128 / ITU-R BS.1770-5 loudness plus 4x oversampled true-peak Audio QC.
- **Subtitles and bitmap extraction**<br>
  Select embedded tracks, hot-reload two live in-memory `libass` scripts, register custom fonts, measure rendered bounds over SDR reference white on HDR video, run headless 3-tier batch ASS inspection, off-clock transparent ASS RGBA rasterization (`rasterizeASSBitmaps`) with optional strict private-font rendering, and subtitle visual diffs, and extract native PGS and DVD SPU bitmap subtitles or probe standalone `.sup` files.
- **Disc inspection and lossless export**<br>
  The GPL build supports `VIDEO_TS` DVD folders, UDF images, and lossless title export. Both builds support decrypted Blu-ray `BDMV` folders, multi-PlayItem `.mpls` playback, pre-flight remux planning (`inspectBDMVPlaylistRemux`), and lossless Matroska export with structured remux reports (`exportBDMVPlaylistLosslessWithReport`).

## Requirements

- **Platform:** macOS 27.0+ on Apple Silicon (`arm64` only)
- **Toolchain:** Swift 6.4+ in Swift 6 language mode

## Installation

Add Psycho Frame to your host app's `Package.swift`. Release tags pin a prebuilt, SHA-256 verified `XCFramework` from GitHub Releases, so downstream apps do not need a local FFmpeg build.

```swift
// Package dependencies
.package(url: "https://github.com/MobiusGT/Psycho-Frame.git", from: "0.4.1")

// Target dependencies
.product(name: "PsychoFrame", package: "Psycho-Frame")
```

`v0.4.1` pins the prebuilt `deps-0.4.0` `PsychoFrameDeps` GPL `XCFramework` by default (FFmpeg 9.1, `libzimg` v3.0.6, `libavfilter`, `libass`, `dav1d`, `libdvdread`, `libdvdnav`). An optional `deps-0.4.0` LGPL `XCFramework` is published alongside it without DVD-Video or `pullup`.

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

The `main` branch points `Package.swift` at a local gitignored `vendor/PsychoFrameDeps.xcframework`. To build it locally (requires Xcode 27, Python 3, and Homebrew build tools `meson`, `ninja`, `nasm`, `pkg-config`, `make`, `autoconf`, `automake`, and `libtool` on `PATH`):

```sh
scripts/deps.sh
scripts/package-xcframework.sh
```

Set `PSYCHOFRAME_FLAVOR=lgpl` before running both scripts to build the LGPL bundle without DVD-Video support.

## Standalone test harness (`PsychoFrameHarness.app`)

This repository includes a standalone macOS inspection workbench (`PsychoFrameHarness.app`) for testing Psycho Frame features including live playback, synchronized A/B comparison, opt-in Metal video scopes, HDR provenance, audio QC, scanners, contact sheets, and still export. It is not a general-purpose media player. **Releases ship the SwiftPM library only. No prebuilt harness or `.dmg` is published.**

With the [local XCFramework](#local-checkout-development-on-main) in place, build and launch the app from the repository root.

```sh
scripts/package-harness-app.sh
open build/PsychoFrameHarness.app
```

For silent, headless checks, run the bundled executable directly.

```sh
harness=build/PsychoFrameHarness.app/Contents/MacOS/PsychoFrameHarness
"$harness" --self-test
"$harness" --smoke-test "/path/to/media.mkv"
```

The self-test needs the GPL build, Metal, `ffmpeg` with `libx264`, and `mkvpropedit`. See the [harness guide](Examples/PsychoFrameHarness/README.md) for disc inputs, debug builds, and offscreen snapshots.

<details>
<summary>Harness screenshots</summary>

![Dark harness with a subtitled sunset, safe areas and the picture inspector](assets/screenshots/harness-main-dark.png)
*Subtitle bounding-box verification against action and title safe areas.*

![Dark harness showing a magnified synthetic frame and raw software decoder settings](assets/screenshots/harness-inspect-dark.png)
*Magnified storage-pixel inspection at 2x zoom with nearest-neighbor scaling and raw software decode.*

</details>

## Documentation

| Guide | Purpose |
| --- | --- |
| [Integration Guide](docs/INTEGRATION.md) | Host-app setup, 25-case capability matrix, Metal YCbCr binding, subtitle QC, HDR output, and off-clock tools |
| [API Reference](https://github.com/MobiusGT/Psycho-Frame/tree/main/Sources/PsychoFrame/PsychoFrame.docc) | `Sources/PsychoFrame/PsychoFrame.docc`: open the package in Xcode and choose Product > Build Documentation |
| [Architecture](docs/ARCHITECTURE.md) | Additive fork design, module boundaries, and upstream seam strategy |
| [Releasing](docs/RELEASING.md) | Building and publishing pinned `XCFramework` releases and SwiftPM tags |
| [Upstream Sync](docs/UPSTREAM_SYNC.md) | Tracking and triaging patches from `sdusteric/reel` |
| [Third-Party Licenses](THIRD_PARTY_LICENSES.md) | Complete dependency versions, licenses, and notice attributions |

## AI Disclosure

Psycho Frame was built with AI assistance from OpenAI GPT-6.3 Astra, Google Gemini 4 Neon, and Anthropic Claude Opus 5.5 for architecture, implementation, and cross-review.

## Attribution

Psycho Frame builds on Eric Lee's [Reel](https://github.com/sdusteric/reel). Bundled static media dependencies include FFmpeg 9.1, `zimg`, `libass`, `dav1d`, `freetype`, `fribidi`, `harfbuzz`, and (in GPL builds) `libdvdread` and `libdvdnav`.

## License

The Psycho Frame Swift source code is licensed under the [MIT license](LICENSE). The default static dependency bundle that release tags pin (`deps-0.4.0` for `v0.4.1`) is **GPL-3.0-or-later** (enabling `libdvdread`, `libdvdnav`, and `pullup`). An optional **LGPL-2.1-or-later** build omits DVD-Video support and `pullup` while keeping Blu-ray `BDMV`, `zscale`, `fieldmatch`, `decimate`, and standalone `sup` demuxing. See [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for full third-party license terms and notices.
