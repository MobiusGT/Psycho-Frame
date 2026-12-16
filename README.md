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

Psycho Frame is an embeddable Swift package for macOS. It renders video and subtitles while your app owns the controls, menus, and window. System media controls and Picture-in-Picture stay off by default.

## Capabilities

- **Playback and geometry**<br>
  Embed `PsychoFrameViewport` in SwiftUI or AppKit. Read `PlaybackClock` in a leaf view. Control crop, aspect ratio, scaling, zoom, and pan.
- **Frame inspection**<br>
  Use VideoToolbox or raw software decode, inspect interlaced fields, step through a memory-capped frame buffer, and bind zero-copy YCbCr planes to Metal.
- **Subtitles**<br>
  Select embedded tracks, hot-reload two live ASS scripts, register fonts, and measure rendered bounds. Subtitles use SDR reference white over HDR video.
- **Timeline tools**<br>
  Index packets, capture frames off the playback clock, extract audio peaks, loop ranges, sync players, and export clips without re-encoding.
- **Disc inspection**<br>
  The GPL build supports DVD folders, images, and lossless title export. Both builds support decrypted Blu-ray folders and multi-clip `.mpls` playback and Matroska export starting in **v0.2.0**.
- **HDR output (v0.2.0)**<br>
  HDR10 and HLG use EDR by default. Set `hdrOutputEnabled = false` to tone-map to SDR while playing or paused.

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

## Standalone test harness (`PsychoFrameHarness.app`)

This repository includes a standalone macOS utility for testing and inspecting Psycho Frame. It is not a general-purpose media player. **Releases ship the SwiftPM library only. No prebuilt harness or `.dmg` is published.**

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
