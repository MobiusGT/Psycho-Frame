# Psycho Frame Architecture (Consolidated Spec Lock)

Psycho Frame is a macOS 27+ (`arm64`, Swift 6) library-only Swift Package built as an additive layer over `ReelCore` and `ReelEngine` (forked from `sdusteric/reel`).

## 1. Module and Dependency Graph

```text
Downstream App / Tool
        |
        v
  [PsychoFrame]   (public library product; Swift 6 strict concurrency; additive facade & opt-in features)
     /     \
    v       v
[ReelEngine]  [ReelCore]   (optional public library products; upstream-tracked with minimal seam hooks)
   /    \
  v      v
[CReelDeps] [ReelObjCSupport]
    |
    v
PsychoFrameDeps.xcframework  (M1 target: static arm64 FFmpeg/libass/dav1d behind GPL/LGPL flavor seam)
```

- **Public SwiftPM Products:** `PsychoFrame` (primary), plus `ReelCore` and `ReelEngine` for low-level consumers.
- **Local Verification Harness (non-product):** `reelctl` executable target, `ReelCoreTests`, `ReelEngineTests`, and future `PsychoFrameTests`.
- **Excluded Upstream Targets:** `ReelUI`, `Reel` (standalone app), `ReelUITests`, `ReelTests`, and `Sparkle` are excluded from `Package.swift`.
- **Concurrency Isolation:**
  - `PlaybackEngine` (actor in `ReelEngine`) serializes demux, decode, seek generations, and audio/video render state.
  - `PsychoFrameController` (`@MainActor`) exposes coarse observable playback state and async control commands to host apps.
  - `PlaybackClock` isolates high-frequency time queries and observation from `PsychoFrameController` so >10 Hz time updates do not trigger broad SwiftUI invalidation.
  - CPU-heavy offline tools run off the main actor (`nonisolated` async / structured task groups).
- **Strict Additive Boundary:** New logic lives under `Sources/PsychoFrame/` or additive extension files (`ReelEngine+<Feature>.swift`). Upstream `ReelCore`/`ReelEngine` edits stay limited to surgical hook seams.

## 2. Consolidated Public API Surface

### `PsychoFrameConfiguration` (`Sendable, Hashable`)

Immutable value configuration passed when creating a controller. Every bespoke capability defaults to disabled and incurs zero overhead when off:

- **Base playback:** hardware decoding preference, audio output mode (audible playback vs. headless silent), open timeout, subtitle discovery/prefetch.
- **GOP Ring Buffer:** `gopRingBuffer: GOPRingBufferConfiguration?` (nil = disabled; when set, enforces `maxBytes` cap).
- **Frame Tap:** `frameTap: FrameTapConfiguration?` (nil = disabled; controls delivery policy and backpressure).
- **Raw Interlaced SW Decode:** `rawInterlacedSoftwareDecode: Bool` (false = standard HW/deinterlaced pipeline; true = software decode without automatic deinterlacing so raw interlaced fields/frames pass through).
- **In-Memory `libass` Hot-Reload:** `inMemorySubtitleHotReload: Bool` (false = standard file/embedded subtitle loading; true = accepts in-memory ASS script replacement without temp files or demux restart).
- **External Audio Sync:** `externalAudioSync: ExternalAudioSyncConfiguration?` (nil = disabled; attaches an external audio source with exact PTS offset).
- **`VIDEO_TS` Catalog:** `videoTSCatalogEnabled: Bool` (false = disabled; requires the GPL build flavor with `libdvdread`/`libdvdnav`).
- **Opt-In Utilities:** `telemetryEnabled: Bool`, `thumbnailStrip: ThumbnailStripConfiguration?`, plus on-demand `PsychoFrameTools` entry points.

### `PsychoFrameController`

Primary host-facing playback controller wrapping `PlaybackEngine`:

- Lifecycle and transport: `open(_:)`, `openVideoTSTitle(_:titleIndex:)`, `play()`, `pause()`, `seek(_:)`, `stepFrame(by:)`, `close()`.
- Track and timing controls: audio/video/subtitle selection, playback rate, A-B and file looping, audio/subtitle delay, output device selection.
- Bespoke hooks: install/clear zero-copy frame tap, hot-reload in-memory ASS subtitle data, attach/offset external audio track, inspect active GOP ring buffer window, read latest pipeline telemetry snapshot.
- Exposes coarse observable state (`mediaInfo`, `playbackState`, `tracks`, `rate`, `loop`) and a dedicated `clock: PlaybackClock`.

### `PlaybackClock`

Dedicated timing seam backed by `AVSampleBufferRenderSynchronizer`:

- Exact instantaneous queries: current `MediaTime` / `CMTime`, effective playback rate, host-time mapping, and seek generation.
- Throttled async time stream (`AsyncStream<MediaTime>`) with configurable update cadence so scrubbers and timecodes observe time independently of coarse controller state.
- Frame-accurate step coordination with the GOP ring buffer and `SeekExecutor`.

### `PsychoFrameViewport`

Minimal SwiftUI (`NSViewRepresentable`) and AppKit video presentation surface:

- Hosts `AVSampleBufferDisplayLayer` (for direct VideoToolbox / HDR / EDR presentation) and an optional subtitle overlay layer.
- Binds cleanly to a `PsychoFrameController` with aspect-fit / fill gravity and resize handling.
- Contains zero playback chrome, HUD, menus, or `ReelUI` dependencies.

### `PsychoFrameTools`

Namespace for standalone, headless, and opt-in analysis utilities:

- `PipelineTelemetry` (live engine telemetry snapshot/stream)
- `AudioPeakExtractor` (exact-PTS audio peak extraction)
- `ThumbnailStripGenerator` (background keyframe thumbnail strip)
- `FrameChecksum` (headless luma-plane checksum)
- `VideoTSCatalog` (`VIDEO_TS` directory/ISO title, chapter, angle, and stream enumeration in GPL builds)

## 3. Zero-Copy Native YCbCr Frame Tap Contract

When enabled in `PsychoFrameConfiguration`, the frame tap delivers each presented or decoded frame without RGB conversion or GPU-to-CPU readback on the hot path:

```swift
public struct TappedVideoFrame: Sendable {
    public let pixelBuffer: CVReadOnlyPixelBuffer   // IOSurface-backed native YCbCr (e.g. 420v, 420f, x420)
    public let color: ColorMetadata                 // Primaries, transfer, matrix, range, HDR static metadata
    public let pts: MediaTime
    public let duration: MediaTime
    public let decoderKind: VideoDecoderKind
    public let generation: UInt64
    public let isInterlaced: Bool

    // Lazy, caller-triggered conversions (never run on the hot playback path):
    public func makeBGRA() throws -> BGRAFrameBuffer
    public func makeCGImage() throws -> CGImage
}
```

- **Native YCbCr Preservation:** `pixelBuffer` retains the `IOSurface`-backed `CVPixelBuffer` directly from VideoToolbox or software decode (`CVReadOnlyPixelBuffer` for Swift 6 `Sendable` safety). Metal/CoreImage consumers bind its planes directly with zero copy.
- **`ColorMetadata`:** Value type (`Sendable, Hashable`) capturing primaries, transfer function, YCbCr matrix, full/limited range, mastering display color volume, and content light level (`MaxCLL`/`MaxFALL`), bridged cleanly from `ReelEngine.VideoColor` and `ReelCore.ColorInfo`.
- **Lazy `makeBGRA()` and `makeCGImage()`:** Perform color-managed conversion strictly on demand when a caller requests CPU BGRA bytes or a `CGImage`, honoring `ColorMetadata` and HDR tone-mapping rules.
- **Zero-Cost Disabled Path:** When `frameTap` is `nil`, the video output path holds no tap closure, retains zero extra `CVPixelBuffer` references, and constructs no `TappedVideoFrame` or `ColorMetadata` values.

## 4. Memory-Capped GOP Ring Buffer

The GOP ring buffer is an opt-in decoded-frame cache designed for instant backward stepping and micro-scrubbing inside the active GOP without re-seeking to an earlier keyframe:

- **Strict Byte Accounting:** Configured with `maxBytes` (default disabled). Memory usage is accounted from each retained `CVPixelBuffer`'s real `IOSurface` / plane byte footprint (not an arbitrary frame count) so 4K 10-bit streams cannot cause unbounded unified-memory growth.
- **Eviction and Coherence:** Evicts oldest frames FIFO before admitting a new frame that would exceed `maxBytes`. Flushes deterministically on seek generation change, video track switch, stream discontinuity, or `close()`.
- **Lookup Contract:** `stepFrame(by: -1)` and nearby seeks check the ring buffer first; cache hits present immediately without touching the demuxer or decoder. Cache misses fall back transparently to Reel's exact seek path.
- **Zero-Cost Disabled Path:** When `gopRingBuffer` is `nil`, no ring storage is allocated and decoded frames release immediately after presentation.

## 5. Opt-In Utilities (`PsychoFrameTools`)

All four utilities are opt-in and incur zero cost unless invoked or enabled in configuration:

1. **Pipeline Telemetry:** Captures structured snapshots (active HW/SW decoder, packet and frame queue depths, dropped frames, concealed decode errors, last seek latency, GOP ring buffer bytes/frame count, and `EnergyCounters`). When disabled, no telemetry observer or timer runs.
2. **Exact-PTS Audio Peak Extractor:** Decodes a chosen audio stream off the main actor into normalized per-channel peak buckets indexed by exact `MediaTime` PTS intervals, supporting waveform rendering and A/V alignment checks without attaching an audio output device.
3. **Background Keyframe Thumbnail Strip:** Generates a bounded sequence of keyframe thumbnails in the background using Reel's `KeyframeIndex` and `ThumbnailGenerator` seam, honoring cancellation and avoiding involuntary disk writes or idle CPU work when disabled.
4. **Headless Luma Frame Checksum:** Decodes a target frame at an exact `MediaTime` or frame index in headless mode and computes a deterministic checksum over the tightly packed Y (luma) plane bytes (ignoring row stride padding), enabling bit-exact regression testing across FFmpeg/VideoToolbox updates without RGB conversion or GUI dependencies.

## 6. Dependency Packaging and Build-Flavor Seam (M1 Target)

- **Static XCFramework:** M1 consolidates the static `arm64` archives (`libavformat`, `libavcodec`, `libavutil`, `libswscale`, `libswresample`, `libdav1d`, `libass`, `libharfbuzz`, `libfreetype`, `libfribidi`, plus GPL-flavor `libdvdread`/`libdvdnav`) and synced headers into `PsychoFrameDeps.xcframework`, eliminating local `vendor/prefix` paths and `.unsafeFlags` from `Package.swift`.
- **Header Isolation:** Swift's Clang importer only receives headers inside the XCFramework / `CReelDeps`, preventing accidental inclusion of Homebrew FFmpeg headers (`SIGBUS` struct mismatch).
- **Build-Flavor Seam (`gpl` vs. `lgpl`):**
  - `scripts/package-xcframework.sh` compiles the verified prefix flavor into `libPsychoFrameDeps.a`. Both `PsychoFrame` and `ReelEngine` depend directly on the binary target. `PsychoFrame.buildFlavor` calls `CReelDeps` function `psychoframe_deps_is_gpl()` (1 for GPL, 0 for LGPL) for local and release builds.
  - **v1 (`gpl`):** Enables `--enable-gpl --enable-version3` plus `libdvdread`/`libdvdnav` to power `VIDEO_TS` catalog and title playback.
  - **Future Dual Distribution (`Option C`, `lgpl`):** Builds FFmpeg strictly under LGPL 2.1+ without GPL libraries; `VideoTSCatalog` compiles behind a capability flag and returns `.unsupportedInBuildFlavor` cleanly while all core playback and tool APIs remain unchanged.
