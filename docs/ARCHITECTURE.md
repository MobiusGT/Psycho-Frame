# Psycho Frame Architecture (Consolidated Spec Lock)

Psycho Frame is a macOS 27+ (`arm64`, Swift 6) library-only Swift Package built as an additive layer over `ReelCore` and `ReelEngine` (forked from `sdusteric/reel`). This spec incorporates the core architecture plus the App #1 and App #2 addendums across M2 through M6.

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
PsychoFrameDeps.xcframework  (static arm64 FFmpeg 9.1 / libass / dav1d behind GPL/LGPL flavor seam)
```

- **Public SwiftPM Products:** `PsychoFrame` (primary), plus `ReelCore` and `ReelEngine` for low-level consumers.
- **Local Verification Harness (non-product):** `reelctl` executable target, `ReelCoreTests`, `ReelEngineTests`, and `PsychoFrameTests`.
- **Excluded Upstream Targets:** `ReelUI`, `Reel` (standalone app), `ReelUITests`, `ReelTests`, and `Sparkle` are excluded from `Package.swift`.
- **Concurrency Isolation:**
  - `PlaybackEngine` (actor in `ReelEngine`) serializes demux, decode, seek generations, and audio/video render state.
  - `PsychoFrameController` (`@MainActor`, `@Observable`) exposes coarse observable playback state, viewport geometry, session policies, and async control commands to host apps.
  - `PlaybackClock` isolates high-frequency time queries and pull-driven observation from `PsychoFrameController` so >10 Hz time updates do not trigger broad SwiftUI invalidation.
  - CPU-heavy offline tools (`MediaProber`, `VideoPacketIndexer`, GOP window decode, peak extraction, capture, export) run off the main actor (`nonisolated` / `@concurrent`).
- **Strict Additive Boundary:** New logic lives under `Sources/PsychoFrame/` or additive extension files (`PlaybackEngine+<Feature>.swift`, `VideoOutput+<Feature>.swift`, `SoftwareVideoDecoder+Native.swift`). Upstream `ReelCore`/`ReelEngine` edits stay limited to surgical hook seams.

## 2. Embedded System-Media Isolation (Default Off)

Embedded inspection and authoring apps run multiple players alongside user audio or desktop media players. By default, Psycho Frame isolates every instance from OS-wide media controls:

- `integratesWithSystemMediaControls: Bool = false` on `PsychoFrameConfiguration` (and mirrored seam on `PlaybackEngine.Configuration`). Neither `ReelCore`, `ReelEngine`, nor `PsychoFrame` links `MediaPlayer` or touches `MPNowPlayingInfoCenter` / `MPRemoteCommandCenter` unless a future opt-in adapter is explicitly requested.
- `allowsPictureInPicture: Bool = false` on `PsychoFrameConfiguration` (and mirrored seam on `PlaybackEngine.Configuration`). No `AVPictureInPictureController` is created or advertised when off.
- `preventsDisplaySleep = false` for embedded players, including setting `AVSampleBufferDisplayLayer.preventsDisplaySleepDuringVideoPlayback = false`.
- `discoversExternalSubtitles = false`, `prefetchesSubtitles = false`, `generatesThumbnails = false`, and isolated environment (no `REEL_HOME` writes, no IINA watch-later reads, no shared global audio output route overrides).

## 3. Consolidated Public API Surface

### `PsychoFrameConfiguration` (`Sendable, Hashable`)

Immutable value configuration passed when creating a `PsychoFrameController`. Every bespoke capability defaults to disabled and incurs zero runtime cost when off:

- **Base playback and isolation:** `decoderPolicy` (`.automatic` | `.forceSoftwareRaw`), `audioOutputEnabled`, `slowMotionAudioPolicy` (`.pitchCorrected` | `.muteBelow(Double)`), `integratesWithSystemMediaControls = false`, `allowsPictureInPicture = false`.
- **Display and deinterlacing policies:** `viewportDisplayPolicy: ViewportDisplayPolicy = .default` (`cropMode`, `aspectMode`, `scalingFilter`), `deinterlaceMode: DeinterlaceMode = .off` (`.off` | `.automatic`; `.forceSoftwareRaw` always enforces `.off` initially so raw combing remains intact unless explicitly toggled).
- **GOP ring buffer limits:** `gopRingBufferMaxFrames: Int = 24`, `gopRingBufferMaxBytes: Int = 512 * 1024 * 1024` (active only when `.gopRingBuffer` or `.zeroCopyYCbCrFrameTap` / `.frameTap` is enabled).
- **Opt-in capabilities (`Set<PsychoFrameCapability>`):**
  - `.packetIndex` (M3A): zero-decode video packet and keyframe index on open, enabling `packetIndex`, `currentFrameIndex`, and `snapToNearestFrame(ms:)`.
  - `.gopRingBuffer` (M3A): memory-capped decoded GOP ring buffer with `<5 ms` cached stepping, neighborhood access, Pause-to-Play eviction, and memory-pressure eviction.
  - `.zeroCopyYCbCrFrameTap` / `.frameTap` (M3A): zero-copy native YCbCr `CVPixelBuffer` snapshots with lazy `makeBGRA()` / `makeCGImage()`.
  - `.rawInterlacedSoftwareDecode` (M2): forces `libavcodec` software decode preserving native YCbCr subsampling/bit-depth and interlaced fields without deinterlacing.
  - `.pipelineTelemetry` (M2/M3A): `ActivePipelineInfo` plus live `PlaybackDiagnostics`.
  - `.frameTelemetry` (M2): per-frame `FrameMetadata` and optional synchronous observer callback.
  - `.headlessLumaFrameChecksum` (M3A): deterministic FNV-1a luma-plane checksums.
  - `.externalAudioSync` (M3B): external audio track attachment with exact PTS offset.
  - `.exactPTSAudioPeaks` (M3B): active-track exact-PTS audio peak tap and offline peak extraction.
  - `.backgroundKeyframeThumbnailStrip` (M3B): bounded background keyframe thumbnail strip.
  - `.inMemoryLibassHotReload` (M4): dual in-memory `libass` tracks, hot-reload without temp files, custom font injection, rendered bounding rects, and HDR reference white scaling.
  - `.videoTSCatalog` (M5, GPL flavor): `VIDEO_TS` title/chapter/angle/stream enumeration and lossless single-title export.

### `PsychoFrameController` (`@MainActor`, `@Observable`)

Primary host-facing playback controller wrapping `PlaybackEngine`:

- **Lifecycle and transport (M2/M3A):** `attach(displayLayer:)`, `open(_:)`, `play()`, `pause()`, `seek(_:)`, `stepFrame(by:) async throws -> TappedVideoFrame?`, `setRate(_:)`, `close()`.
- **Packet index helpers (M3A, `.packetIndex`):** `packetIndex: VideoPacketIndex?`, `currentFrameIndex: Int?`, `snapToNearestFrame(ms:) -> VideoPacketEntry?`.
- **Frame tap and GOP neighborhood (M3A, `.gopRingBuffer` / `.frameTap`):** `currentFrameSnapshot() async -> TappedVideoFrame?`, `bufferedFrames(around pts: RationalTime?, radius: Int) async -> [TappedVideoFrame]`.
- **Viewport policy, transform, and coordinate mapping (M3A):** `viewportDisplayPolicy: ViewportDisplayPolicy`, `viewportTransform: ViewportTransform`, `videoContentRect: CGRect`, `updateViewportContainerSize(_:)`, `videoContentRect(in:)`, `viewPointToVideoPixel(_:containerSize:)`, `videoPixelToViewPoint(_:containerSize:)`, `viewPointToPlayRes(_:containerSize:playRes:)`.
- **Per-session color override and deinterlace toggle (M3A):** `colorOverride: ColorOverride?`, `deinterlaceMode: DeinterlaceMode`, `setDeinterlaceMode(_:)`, `sourceFieldOrder: FieldOrder`, `isSourceInterlaced: Bool`.
- **Observability (M2/M3A):** `mediaInfo`, `playbackState`, `tracks`, `rate`, `clock: PlaybackClock`, `latestFrameMetadata: FrameMetadata?`, `activePipelineInfo: ActivePipelineInfo?`, `diagnostics: PlaybackDiagnostics?`.
- **Planned M3B/M4/M5 extensions:** bounded A-B playback range and pre-roll, pitch-preserved playback rate and 60 ms frame-step audio bursts, live A/B source swap and clock sync, external audio sync, active-track audio peak tap, off-clock `captureFrame(atMs:includeSubtitles:)`, dual in-memory `libass` tracks with rendered bounding rects, and `openVideoTSTitle(_:titleIndex:)`.

### `PlaybackClock` (`@MainActor`)

Dedicated timing seam backed by `AVSampleBufferRenderSynchronizer` so high-frequency time polling never invalidates `PsychoFrameController` observers:

- Instantaneous queries: `rawTime`, `currentTime` (normalized against stream origin), `mediaTime`, `effectiveRate`, `time(atHostTime:)`, and async `generation`.
- Pull-driven `times(every:)` `AsyncStream<MediaTime>` with zero background timer when unobserved.

### `PsychoFrameTools`

Namespace for standalone, headless, off-main-actor utilities:

- `probe(_ source: MediaSource) async throws -> MediaProbeResult` (M2/M3A: container, streams, `PixelCrop`, SAR/DAR, color metadata, chapters, `fieldOrder`, `isSourceInterlaced`).
- `indexVideoPackets(_ source: MediaSource) async throws -> VideoPacketIndex` (M3A: zero-decode `libavformat` packet scan, presentation-sorted `entries`, `keyframeIndices`, `isVariableFrameRate`, O(log n) `entry(atFrameIndex:)`, `nearestFrame(toPTS:)`, `snapToNearestFrame(ms:)`, `nearestKeyframe(toPTS:direction:)`).
- `lumaChecksum(of pixelBuffer: CVReadOnlyPixelBuffer) -> UInt64` (M3A: deterministic FNV-1a over active luma bytes ignoring row-stride padding).
- **Planned M3B/M5 tools:** `captureFrame(atMs:includeSubtitles:)`, exact-PTS audio peak extractor, background keyframe thumbnail strip generator, lossless clip export, and `VideoTSCatalog` plus lossless single-title `VIDEO_TS` export (GPL build flavor).

### `PsychoFrameViewport` (M6)

Minimal SwiftUI (`NSViewRepresentable`) and AppKit video presentation surface hosting `AVSampleBufferDisplayLayer`, optional subtitle overlay layer, and unified `ViewportDisplayPolicy` / `ViewportTransform` binding, with zero playback chrome or `ReelUI` dependencies.

## 4. Zero-Copy Native YCbCr Frame Tap, Color Override, and Checksum (M3A)

When `.zeroCopyYCbCrFrameTap` (`.frameTap`) or `.gopRingBuffer` is enabled, frames stay in native `IOSurface`-backed, Metal-compatible (`kCVPixelBufferMetalCompatibilityKey: true`) YCbCr `CVPixelBuffer` format (preserving 8/10/12-bit and 4:2:0/4:2:2/4:4:4) with zero eager CPU copy or RGB conversion on the hot path:

```swift
public struct TappedVideoFrame: Sendable {
    public let pixelBuffer: CVReadOnlyPixelBuffer
    public let pts: RationalTime
    public let duration: RationalTime?
    public let metadata: FrameMetadata
    public let effectiveColorMetadata: ColorMetadata
    public let decoderKind: VideoDecoderKind
    public let generation: UInt64
    public let fieldOrder: FieldOrder

    // Lazy, caller-triggered conversions and checksum:
    public func makeBGRA() throws -> CVPixelBuffer
    public func makeCGImage() throws -> CGImage
    public func lumaChecksum() -> UInt64
}
```

- **Per-Session `ColorOverride`:** Optional `primaries`, `transfer`, `matrix`, and `range` overrides on `PsychoFrameController` merge cleanly over stream/frame VUI tags into `effectiveColorMetadata`. Display output applies overridden primaries/transfer/matrix plus crop/PAR via a zero-copy `IOSurface` `CVPixelBuffer` alias (leaving cached `CVReadOnlyPixelBuffer` instances immutable), while `makeBGRA()` and `makeCGImage()` convert on demand using `libswscale` (`sws_setColorspaceDetails`) and ColorSync/HDR tone mapping strictly honoring the effective matrix (BT.601 / BT.709 / BT.2020 / SMPTE 240M) and range (limited vs. full).
- **Deterministic `lumaChecksum()`:** Hashes dimensions, sample width, and active luma pixels row by row respecting `bytesPerRow` stride (excluding padding bytes) using 64-bit FNV-1a for bit-exact headless CI checks.
- **Zero-Cost Disabled Path:** When frame tap and ring buffer are disabled, no extra `CVPixelBuffer` references are retained, no `TappedVideoFrame` values are constructed, and `currentFrameSnapshot()` returns `nil`.

## 5. Memory-Capped GOP Ring Buffer (M3A)

The GOP ring buffer provides `<5 ms` backward and forward frame stepping and multi-frame neighborhood inspection (such as 5-frame 3:2 pulldown filmstrips) while paused:

- **Dual Cap (Frames and Real Bytes):** Bounded by both `gopRingBufferMaxFrames` (default `24`) and `gopRingBufferMaxBytes` (default `512 MiB`), accounted from `IOSurfaceGetAllocSize` (falling back to summed plane `bytesPerRow * height`).
- **Software Pool Headroom:** When the ring buffer is active, `SoftwareVideoDecoder` raises its `CVPixelBufferPool` allocation threshold to `max(12, maxFrames + 12)` so retaining up to `maxFrames` decoded buffers never stalls the software decode pool.
- **Zero Footprint During Playback and Under Pressure:**
  - Transitioning from Pause to Play immediately evicts all cached frames (0 frames, 0 bytes retained during normal playback).
  - A dedicated `DispatchSource.makeMemoryPressureSource` (registered only when the ring buffer is enabled) shrinks on `.warning` and evicts all frames on `.critical`.
  - Flushes on file close, reopen, or `deinterlaceMode` change.
- **Fast Path and Refill:** Stepping within cached frames presents directly through `PlaybackEngine.presentCachedFrame` (`synchronizer.setRate(0, time:)` + `VideoOutput` immediate enqueue) in `<5 ms` without touching the decoder. Cache misses or unbuffered `bufferedFrames(around:radius:)` windows decode a centered contiguous presentation-order window from the nearest preceding keyframe (reading from `PacketStore` in RAM when covered, falling back to `MediaSource`).

## 6. Viewport Display Policy, Unified `ViewportTransform`, and Coordinate Mapping (M3A)

Pure value-type geometry (`ViewportGeometry`) drives both presentation sync and bidirectional coordinate picking:

- **`ViewportDisplayPolicy`:**
  - `cropMode`: `.mkvPixelCrop` (applies Matroska `PixelCrop*` via CoreVideo clean aperture without breaking VideoToolbox decode) vs. `.rawCoded` (full uncropped coded grid).
  - `aspectMode`: `.displayDAR` (SAR/DAR square-pixel scaling) vs. `.storagePAR` (1:1 unscaled storage pixels).
  - `scalingFilter`: `.linear` vs. `.nearest` (synced to `AVSampleBufferDisplayLayer` magnification/minification filters).
- **`ViewportTransform`:** `zoom` (clamped `1.0...32.0`) and `pan` (clamped against fitted content overflow so the frame stays anchored inside the container).
- **Bidirectional Mappers:** Exact post-crop, SAR-aware, rotation-aware, zoom/pan-aware `videoContentRect(in:)`, `viewPointToVideoPixel(_:containerSize:)`, `videoPixelToViewPoint(_:containerSize:)`, and `viewPointToPlayRes(_:containerSize:playRes:)` (mapping directly into ASS `PlayResX x PlayResY` script coordinates, returning `nil` on letterbox/pillarbox margins).

## 7. Live `PlaybackDiagnostics` and Deinterlace Control (M3A)

- **`DeinterlaceMode` (Default `.off`):** Wraps `ReelEngine.Deinterlacer` (Metal GPU comb filter) behind a runtime-toggleable atomic flag on `PipelineShared`. Upstream `PlaybackEngine.Configuration` keeps deinterlacing on by default for upstream `ReelEngineTests`; `PsychoFrameConfiguration` defaults to `.off` (and forces `.off` when `.forceSoftwareRaw` is active) while exposing `fieldOrder` and `isSourceInterlaced` on `MediaProbeResult`, `FrameMetadata`, and `PsychoFrameController`.
- **`PlaybackDiagnostics` (Opt-in via `.pipelineTelemetry`):** Reports `droppedFrameCount`, `lastDecodeTimeMs` (measured per decoded frame only when `.pipelineTelemetry` is enabled), `effectiveFPS` (rolling presentation window), and `avSyncOffsetMs` (video PTS minus synchronizer clock in milliseconds). Remains `nil` with zero timing overhead when `.pipelineTelemetry` is off.

## 8. Dependency Packaging, Build-Flavor Seam, and Versioned Release Flow

- **Static XCFramework:** `scripts/deps.sh` and `scripts/package-xcframework.sh` compile and package static `arm64` libraries (`libavformat`, `libavcodec`, `libavutil`, `libswscale`, `libswresample`, `libdav1d`, `libass`, `libharfbuzz`, `libfreetype`, `libfribidi`, plus GPL-flavor `libdvdread`/`libdvdnav`) and synced headers into `PsychoFrameDeps.xcframework` with zero `.unsafeFlags` in `Package.swift`.
- **Header Isolation:** Swift's Clang importer only receives headers inside the XCFramework / `CReelDeps`, preventing accidental inclusion of Homebrew FFmpeg headers (`SIGBUS` struct mismatch).
- **Build-Flavor Seam (`gpl` vs. `lgpl`):**
  - `PsychoFrame.buildFlavor` calls `psychoframe_deps_is_gpl()` from the linked archive (`1` for GPL, `0` for LGPL) with zero filesystem probes or SwiftPM flavor flags.
  - **v1 (`gpl`):** Enables `--enable-gpl --enable-version3` plus `libdvdread`/`libdvdnav` for `VIDEO_TS`.
  - **Future Dual Distribution (`Option C`, `lgpl`):** Omits GPL libraries cleanly while preserving all core playback and analysis APIs.
- **Independent GitHub Release Distribution Flow:**
  1. Trigger `.github/workflows/build-deps-xcframework.yml` via `workflow_dispatch` with `flavor` (`gpl` or `lgpl`) and an existing `release_tag` (e.g. `deps-0.1.0`).
  2. CI builds on `xcode-27` (`arm64`), verifies `swift package compute-checksum`, and uploads `PsychoFrameDeps-<flavor>.xcframework.zip` and `PsychoFrameDeps-<flavor>.xcframework.zip.sha256` to that GitHub Release.
  3. On a release branch/commit for downstream apps, update `Package.swift`'s `release = (tag, flavor, checksum)` tuple to point `.binaryTarget(name: "PsychoFrameDeps", url: ..., checksum: ...)` at the uploaded asset, verify `swift package dump-package`, and tag the SwiftPM version (e.g. `0.1.0`). Mainline local development keeps `release = nil` using local `vendor/PsychoFrameDeps.xcframework`.
