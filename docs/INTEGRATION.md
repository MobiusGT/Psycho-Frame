# Embedding Psycho Frame

## Quick start

Use Swift 6.4+ in Swift 6 mode on macOS 27+ (Apple Silicon). Add these entries to the host's SwiftPM manifest. For a local checkout, follow the [installation notes](../README.md).

```swift
// Package dependencies
.package(url: "https://github.com/MobiusGT/Psycho-Frame.git", from: "0.4.1")

// Host target dependencies
.product(name: "PsychoFrame", package: "Psycho-Frame")
```

Mount one `EmbeddedPlayer(url:)` per document with a local file URL. This example assumes the view's lifetime matches the window's. System media controls and Picture-in-Picture stay off by default.

```swift
import SwiftUI
import CoreMedia
import PsychoFrame

struct EmbeddedPlayer: View {
    let url: URL
    @State private var controller = PsychoFrameController(configuration: PsychoFrameConfiguration())
    @State private var problem: String?

    var body: some View {
        @Bindable var player = controller
        VStack {
            PsychoFrameViewport(controller: controller, onVideoRectChange: nil)
            if let duration = controller.durationSeconds {
                Scrubber(clock: controller.clock, duration: duration) { seconds, exact in
                    controller.seekCoalesced(
                        to: CMTime(seconds: seconds, preferredTimescale: 1_000_000), exact: exact)
                }
            }
            HStack {
                Button("Play") { Task { await controller.play() } }
                Button("Pause") { Task { await controller.pause() } }
                Button("+5 s") { run { try await controller.seek(bySeconds: 5) } }
                Button("Next keyframe") { run { try await controller.seekToKeyframe(direction: .forward) } }
                Slider(value: $player.volume, in: 0...1)
                Toggle("Mute", isOn: $player.isMuted)
            }
            .disabled(controller.mediaInfo == nil)
            if let problem { Text(problem) }
        }
        .task(id: url) {
            problem = nil
            do { try await controller.open(.file(url)) }
            catch is CancellationError { return }
            catch { problem = error.localizedDescription }
        }
        .onDisappear { Task { await controller.teardown() } }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            problem = nil
            do { try await action() }
            catch is CancellationError { return }
            catch { problem = error.localizedDescription }
        }
    }
}

private struct Scrubber: View {
    let clock: PlaybackClock
    let duration: Double
    let seek: (Double, Bool) -> Void
    @State private var seconds = 0.0
    @State private var dragging = false

    var body: some View {
        HStack {
            Text(seconds, format: .number.precision(.fractionLength(3))).monospacedDigit()
            Slider(value: Binding(get: { seconds }, set: {
                seconds = $0
                seek($0, !dragging)
            }), in: 0...duration, onEditingChanged: { editing in
                dragging = editing
                if !editing { seek(seconds, true) }
            })
        }
        .task(id: ObjectIdentifier(clock)) {
            for await time in clock.times(every: .milliseconds(33)) where !dragging {
                seconds = min(duration, max(0, time.seconds))
            }
        }
    }
}
```

Use fast previews during a drag and commit an exact seek on release. Keyframe jumps use the container index while the optional `.packetIndex` (also spelled `.exactPacketIndex`) builds in the background. Use `await controller.waitForPacketIndex()` only for work that needs every frame. Seeking cancels a pending scan. On mounted shares the controller defers automatic indexing during playback.

## Opt-in capabilities

`PsychoFrameConfiguration.enabledCapabilities` starts empty (all 25 cases off). `PsychoFrameConfiguration.default` also keeps `integratesWithSystemMediaControls = false`, `allowsPictureInPicture = false`, `deinterlaceMode = .off`, `embeddedSubtitlePolicy = .off`, `resourceBudget = nil`, and `av1FilmGrainPolicy = .default`. Each `PsychoFrameCapability` below adds no work when omitted unless another setting enables the same path. Stateless tools run only when called, and gated calls reject immediately with typed errors before opening files or allocating buffers or Metal pipelines. Use `CapabilityReport` to inspect compiled, machine, source, and configuration states without probing hardware, and supply an optional `ResourceBudgetConfiguration` or shared `ResourceBudgetCoordinator` to bound concurrent inspection memory.

| Case | Enables | When omitted |
| --- | --- | --- |
| `.packetIndex` (`.exactPacketIndex`) | Demux-only packet and keyframe lookup | No controller index scan |
| `.gopRingBuffer` | Bounded decoded neighborhood and cached steps | No cache or pressure monitor unless tapping |
| `.zeroCopyYCbCrFrameTap` (`.frameTap`) | Native snapshots via the same ring | No separate tap work. Ring alone also provides snapshots |
| `.rawInterlacedSoftwareDecode` | Field-preserving software decode | Automatic decoder unless `.forceSoftwareRaw` |
| `.inMemoryLibassHotReload` (`.liveASSOverride`) | Two live ASS slots and custom fonts | No live scripts or custom font registration |
| `.subtitleBoundingRects` | Rendered region bounds | No bounds collection |
| `.boundedRangePlayback` | A-B playback, looping and pre-roll | No range observer |
| `.frameStepAudioBurst` | Short audio preview on step | No burst decoding |
| `.sourceSwap` | Source replacement with position preservation | No swap probe |
| `.clockSync` | Leader-driven follower sync | No drift checks |
| `.offClockFrameCapture` | Controller stills with optional subtitles | No capture reader |
| `.externalAudioSync` | Offset external soundtrack | No external reader |
| `.videoTSCatalog` (`.videoTSDVD`) | GPL DVD title playback on the controller | No controller DVD session |
| `.bdmvCatalog` (`.bdmv`) | Decrypted Blu-ray playlist playback, both flavors | No controller Blu-ray session |
| `.pipelineTelemetry` | Live pipeline diagnostics | No pipeline statistics |
| `.frameTelemetry` | Detailed per-frame reporting and handler | No handler. Raw taps still carry frame details |
| `.exactPTSAudioPeaks` (`.audioPeakTap`) | Active-track waveform with timing | No background peak extraction |
| `.backgroundKeyframeThumbnailStrip` | Controller thumbnail stream | No thumbnail job |
| `.headlessLumaFrameChecksum` | Declares checksum intent only | No automatic hashing either way. Call `frame.lumaChecksum()` explicitly |
| `.dualSourceMetalTap` | Concurrent Metal frame access and `.hardwarePlayRawPause` refinement | No Metal tap queue or raw pause refinement |
| `.autoAlignment` | Hybrid audio/visual piecewise timeline alignment solver | Rejects before reading files or creating FFT plans |
| `.hdrStillExport` | Pure-Swift PNG Third Edition HDR/SDR still encoding and export | Rejects before rasterizing or touching disk |
| `.videoScopes` | Opt-in Metal and software video scopes (`VideoScopeEngine`) | Rejects before compiling Metal shaders or allocating GPU scratch buffers |
| `.assBatchInspection` | Off-clock 3-tier batch ASS inspection, transparent ASS RGBA rasterization, and visual subtitle diff | Rejects before reading scripts or creating `libass` instances |
| `.bitmapSubtitleExtraction` | Pull-based PGS and DVD SPU bitmap subtitle extraction | Rejects before demuxing or decoding bitmap subtitles |

## HDR output

HDR10 (PQ) and HLG video uses the display's EDR headroom by default. `hdrOutputEnabled` is a
session setting like `viewportDisplayPolicy`, not a capability: it costs nothing either way because
it only changes the display layer. Seed it from the configuration and bind it to a control:

```swift
let controller = PsychoFrameController(configuration: PsychoFrameConfiguration(hdrOutputEnabled: true))

@Bindable var player = controller
Toggle("HDR", isOn: $player.hdrOutputEnabled)

switch controller.hdrOutputMode {
case .standardDynamicRange: break   // SDR video, or nothing open: the toggle has no effect
case .extendedDynamicRange: break   // HDR video with native EDR headroom
case .toneMappedToSDR: break        // HDR video tone-mapped into SDR
}
```

- On sets `preferredDynamicRange = .high` on the display layer. Off sets `.standard` with
  `toneMapMode = .ifSupported`, so Core Animation tone-maps PQ and HLG into SDR instead of clipping.
- Changes apply at once while playing or paused; a paused frame is presented again in place with no
  seek. The value persists across `open` and `close`.
- Decoding is untouched, so VideoToolbox, `.forceSoftwareRaw` and their PQ or HLG pixel buffer
  attachments behave the same under either setting. `colorOverride` decides whether a stream counts
  as HDR, so a PQ override on an SDR stream drives `hdrOutputMode` too.
- Subtitles stay at SDR reference white in both modes. With HDR on, `subtitleReferenceWhiteNits`
  below 203 dims them against BT.2408 reference white; with HDR off they render as plain SDR.
- Hosts that call `attach(displayLayer:)` without `PsychoFrameViewport` get the same policy on their
  layer. To mirror it on another layer, call `HDROutputLayerPolicy(hdrOutputEnabled:).apply(to:)`.
- Off-clock captures, the frame tap, thumbnails and exports keep their own color handling and ignore
  the setting.

## Subtitle authoring and quality control

Run the recipe fragments in throwing async main-actor code. Supply the movie and font URLs and the contents of two `.ass` files as strings. Register fonts once, replace only the edited slot, then switch without reparsing.

```swift
let controller = PsychoFrameController(configuration: PsychoFrameConfiguration(
    enabledCapabilities: [.inMemoryLibassHotReload, .subtitleBoundingRects,
        .boundedRangePlayback, .frameStepAudioBurst, .packetIndex, .gopRingBuffer,
        .exactPTSAudioPeaks, .offClockFrameCapture],
    frameStepAudioBurstDuration: .milliseconds(60),
    viewportDisplayPolicy: .init(cropMode: .mkvPixelCrop, aspectMode: .displayDAR)))
try await controller.open(.file(movie))
let info = try await PsychoFrameTools.probe(.file(movie))
try await controller.registerFonts([.fileURL(font)])
try await controller.setLiveASSOverride(draft, slot: .primary)
try await controller.setLiveASSOverride(revision, slot: .secondary)
await controller.setActiveLiveASSSlot(.secondary) // Use .primary for A.
if let track = info.subtitleTracks.first {
    try await controller.selectSubtitleTrack(track.streamIndex)
    await controller.setSubtitleVisibility(embedded: true, liveOverride: false)
}
await controller.setSubtitleVisibility(embedded: false, liveOverride: true)
```

`PsychoFrameConfiguration.embeddedSubtitlePolicy` defaults to `.off`. On load, embedded subtitles stay unselected until the host calls `selectSubtitleTrack(_:)`. Use `.respectDefaultFlags` to show the first supported DEFAULT track, falling back to FORCED, or `.forcedOnly` to show only a FORCED track. Manual selection, `setSubtitleVisibility` and live ASS overrides remain independent. Audio uses the first DEFAULT track or the first audio stream.

For collision checks, call `await controller.setSubtitleVisibility(embedded: true, liveOverride: true)`. Draw in a viewport overlay using local points, origin at top left. The viewport applies MKV `PixelCrop*` insets (`info.pixelCrop`) and display aspect before zoom and pan. Don't crop again.

```swift
let overlay = GeometryReader { proxy in
    let size = proxy.size
    if let geometry = controller.viewportGeometry {
        let picture = controller.videoContentRect(in: size)
        let safe = picture.insetBy(dx: picture.width * 0.1, dy: picture.height * 0.1)
        let boxes = controller.renderedSubtitleRects.map { geometry.viewRect(for: $0, in: size) }
        Path(safe).stroke(.yellow)
        ForEach(boxes.indices, id: \.self) { i in
            let overlap = boxes.indices.contains { j in i != j && boxes[i].intersects(boxes[j]) }
            Path(boxes[i]).stroke(overlap || !safe.contains(boxes[i]) ? Color.red : Color.green)
        }
    }
}.allowsHitTesting(false)
```

Apply `.overlay { overlay }` to the viewport. Red marks overlaps or unsafe bounds. The 10% inset is a host choice. The viewport's `onVideoRectChange` callback also reports the transformed `videoContentRect`.

For dual audio, bind the picker to `info.audioTracks` and pass the selected stream index. Observe `controller.audioPeaks?.buckets` for the refreshed waveform after each switch.

```swift
if let alternate = info.audioTracks.dropFirst().first {
    try await controller.selectAudioTrack(alternate.streamIndex)
}
try await controller.playRange(PlaybackRange(startMs: 5000, endMs: 8000),
                               preRoll: .milliseconds(500), loop: true)
func stopLoopAndStep() async throws {
    controller.cancelActiveRange()
    await controller.pause()
    _ = try await controller.stepFrame(by: 1)
}
let still = try await controller.captureFrame(atMs: 6000, includeSubtitles: true)
```

Each pass starts at 4.5 s with an exclusive 8 s boundary. An unmuted step previews about 60 ms of active audio. The still uses the visible subtitle layers without moving the clock.

## Disc and archival inspection with raw fields and telecine

`.forceSoftwareRaw` enables raw decode and enforces `deinterlaceMode` of `.off`. Use 1.0 through 4.0 for 100% to 400% of the aspect-fitted picture. Pan is clamped in points. For physical 1:1 at 100%, size the unzoomed viewport to the coded dimensions divided by the display scale.

```swift
let config = PsychoFrameConfiguration(
    enabledCapabilities: [.gopRingBuffer, .zeroCopyYCbCrFrameTap,
        .frameTelemetry, .videoTSCatalog, .externalAudioSync, .clockSync],
    decoderPolicy: .forceSoftwareRaw,
    viewportDisplayPolicy: .init(cropMode: .rawCoded, aspectMode: .storagePAR,
                                 scalingFilter: .nearest),
    dvdCSSLibraryPath: cssURL)
let controller = PsychoFrameController(configuration: config)
try await controller.open(.file(movie))
controller.viewportTransform = ViewportTransform(zoom: 4, pan: CGPoint(x: 32, y: 0))
await controller.pause()
if let frame = try await controller.stepFrame(by: -1) {
    print(frame.metadata.interlaced, frame.metadata.repeatPict as Any)
}
func preview601(_ enabled: Bool) {
    controller.colorOverride = enabled ? ColorOverride(matrix: .bt601) : nil
}
```

Step by `1` to advance. For file-based VFR work, add `.packetIndex` for indexed frame targets. The `<5 ms` target applies to cached GOP hits. Refills can require decoding. Inspect successive frames for cadence and keep an unknown `repeatPict` distinct from zero.

### Zero-copy Metal planes

For 8-bit NV12, create a `CVMetalTextureCache` once per device. Pass the stepped `TappedVideoFrame` or a snapshot from `await controller.currentFrameSnapshot()`. Keep both returned wrappers alive through GPU completion. Other layouts need matching plane formats.

```swift
import CoreVideo
import Metal

func bindNV12(_ frame: TappedVideoFrame, cache: CVMetalTextureCache,
              encoder: any MTLRenderCommandEncoder) -> [CVMetalTexture]? {
    guard frame.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
          frame.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return nil }
    return frame.pixelBuffer.withUnsafeBuffer { buffer in
        var planes = [CVMetalTexture]()
        for (i, format) in [MTLPixelFormat.r8Unorm, .rg8Unorm].enumerated() {
            var ref: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, buffer, nil, format, CVPixelBufferGetWidthOfPlane(buffer, i),
                CVPixelBufferGetHeightOfPlane(buffer, i), i, &ref)
            guard status == kCVReturnSuccess, let ref,
                  let texture = CVMetalTextureGetTexture(ref) else { return nil }
            encoder.setFragmentTexture(texture, index: i)
            planes.append(ref)
        }
        return planes
    }
}
```

### VIDEO_TS, DVD images and comparison

For Open panels and drops, pass all selected URLs together. Enable `.videoTSCatalog` for DVD playback. A single IFO or BUP discovers its sibling VOB parts. A lone unpaired VOB remains a regular file.

```swift
let selection = try await DVDFolderResolver.resolve(urls)
try await controller.load(selection)
```

With `VIDEO_TS.IFO`, the resolver prefers the longest playable title in the selected `preferredTitleSetNumber` and keeps the whole disc in `selection.catalog`. Use `try await controller.load(selection.selectingTitle(index))` to switch titles. Without a disc manager, one standalone set is mapped to set 1 using temporary symlinks. Pass the whole selection to `load` so the last controller's `close()` or `teardown()` removes the staging directory. Resolve the original URLs again to reopen it.

Use the catalog's one-based title number. Pass a disc root, `VIDEO_TS/`, a flat IFO/VOB folder or a DVD-Video UDF `.iso` file as `folder`. The image opens directly without mounting. Here `cssURL` is an optional library URL, and `output` is a new MKV file. Run export on the user's export action.

```swift
if config.isEnabled(.videoTSCatalog) {
    let disc = try await PsychoFrameTools.catalogDVD(at: folder, dvdCSSLibraryPath: cssURL)
    if let title = disc.mainTitle {
        try await controller.load(.dvdTitle(folderURL: disc.rootURL, titleIndex: title.titleIndex), dvdCatalog: disc)
        await controller.play()
        try await PsychoFrameTools.exportDVDTitleLossless(
            from: folder, titleIndex: title.titleIndex, angle: 1, to: output,
            dvdCSSLibraryPath: cssURL)
    }
}
```

### Blu-ray BDMV folders

Enable `.bdmvCatalog` (alias `.bdmv`, available in the `gpl` and `lgpl` flavors). Only decrypted folders play: an AACS or scrambled clip throws `PsychoFrameError.encryptedBDMV`. The same `DVDFolderResolver.resolve(urls)` call accepts a disc root, a `BDMV` folder or one `.mpls` file and returns `.bdmvPlaylist(folderURL:playlistID:angle:)` with the catalog in `selection.bdmvCatalog`. A lone `.m2ts` stays a regular file. Folder and file names match case-insensitively.

The catalog drops playlists with missing clips, stubs under 5 s (unless every playlist is that short) and duplicates (the lowest number wins). `mainPlaylist` is the longest. A playlist plays as one timeline starting at 0: each PlayItem is trimmed to its in and out times, rebased in Swift, and read through its own `mpegts` context, so mounted shares keep the 256 KiB buffered reader. Seeks, `VideoPacketIndex` and GOP stepping cross PlayItem boundaries. Probes carry the STN languages and the playlist chapters. Format details are in [reference/bdmv.md](reference/bdmv.md).

```swift
if config.isEnabled(.bdmvCatalog) {
    let selection = try await DVDFolderResolver.resolve([discRoot])
    try await controller.load(selection)
    try await controller.load(selection.selectingPlaylist(4, angle: 2))   // or openBDMVPlaylist(_:playlistID:angle:)
    try await PsychoFrameTools.exportBDMVPlaylistLossless(
        from: discRoot, playlistID: 4, angle: 2, chapterRange: 2...3, to: output) { fraction in print(fraction) }
}
```

The export writes Matroska with the main video, every audio stream and PGS subtitles, STN languages and playlist chapters, all on one monotonic timeline. 24-bit and 16-bit `pcm_bluray` is rewrapped as big-endian PCM without the pad channel. PGS display sets are merged in Swift. Use `PsychoFrameTools.inspectBDMVPlaylistRemux(from:playlistID:angle:chapterRange:)` to inspect retained and omitted streams, shared-PID audio and Dolby Vision enhancement-layer notes, and exact repacked byte estimates before exporting, and `exportBDMVPlaylistLosslessWithReport` for per-stream packet counts and timestamp corrections.

**SMB and network share I/O note:** `inspectBDMVPlaylistRemux` demuxes and reads the selected packet range across the playlist's `.m2ts` clips to compute exact repacked payload sizes and keyframe lead-in. On large playlists mounted over SMB or other network shares, pre-flight inspection carries the same sequential read I/O cost as scanning that range. Always run it in a cancellable task so cancellation immediately aborts blocking reads and removes any staged export file. Known limit: a TrueHD stream and its AC-3 core share one PID, so only the first stream on that PID is kept.

Interactive DVD opens use IFO chapter times. Leave `.packetIndex` disabled for fast startup on large discs. Explicit packet indexing and multi-chapter export read the full selected range.

The side-by-side comparison methods in [PlaybackComparison.swift](../Sources/PsychoFrame/PlaybackComparison.swift) extend `PsychoFrameController`. Retain both controllers and mount one viewport per side in an `HStack`. Drive transport on the leader. A positive audio offset delays the soundtrack.

```swift
try await controller.attachExternalAudio(
    ExternalAudioSource(url: audioURL, offsetPTS: RationalTime(milliseconds: 80)))
let follower = PsychoFrameController(configuration: PsychoFrameConfiguration(audioOutputEnabled: false))
try await follower.open(.file(reference))
controller.attachFollower(follower)
await controller.play()
func closeComparison() async throws {
    controller.detachFollower(follower)
    await follower.teardown()
    try await controller.attachExternalAudio(nil)
}
```

## Off-clock utilities (`PsychoFrameTools`)

Call these static `PsychoFrameTools` methods independently of a controller. Use `try await` except where a method returns a synchronous value or `AsyncThrowingStream`.

### Probing, packet indexing, and caching

| Method | Result |
| --- | --- |
| `probe(_:)` | Track IDs, timing, 6-field color, HDR10+/Dolby Vision, crop metadata, and standalone `.sup` streams |
| `indexVideoPackets(_:)` | Packet and keyframe index without decoding |
| `indexVideoPacketsCached(for:cache:options:)` | Persistent zlib-compressed, SHA-256-verified `PacketIndexCache` lookup or build |
| `lumaChecksum(of:)` | Deterministic luma checksum for `CVPixelBuffer` or `CVReadOnlyPixelBuffer` |

### Captures, transforms, thumbnails, and contact sheets

| Method / Type | Result |
| --- | --- |
| `captureFrame(from:at:displayPolicy:colorOverride:)` | Video-only still at a `RationalTime` |
| `FrameExtractor` + `SourceTransform` | Batched off-clock `SoftwareVideoFrame` extraction with 10-bit-safe `bwdif`, split IVTC, and `libzimg` scaling |
| `generateThumbnailStrip(from:count:maxDimension:)` | Pull keyframes with `for try await` |
| `extractLumaThumbnails(source:around:frameCount:size:)` | Indexed Y-plane luma probe windows |
| `generateContactSheet(_:)` / `exportContactSheet(_:to:)` | Frame-accurate SDR contact sheets with SMPTE `Timecode` labels and tile metadata |

### Video scopes, HDR color sampling, and still images

| Method | Result |
| --- | --- |
| `computeVideoScopes(for:request:configuration:)` | Opt-in Metal and software video scopes (pixel probe, false-color heatmap, waveform, RGB parade, vectorscope, histogram) |
| `sampleFrameColor(in:at:options:)` / `sampleFrameColor(source:at:normalizedPoint:options:)` | Native YCbCr, range-expanded RGB, display-referred luminance in nits, and BT.2390 SDR reference sRGB |
| `decodeStillImage(from:options:)` | Bounded PNG, JPEG, HEIF, and AVIF decode preserving `cICP`/`mDCV`/`cLLI`, ICC, EXIF, and HDR gain maps |
| `encodeStillPNG(_:options:)` / `exportStillPNG(_:to:options:)` | Pure-Swift PNG Third Edition HDR PQ/HLG 16-bit or BT.2390 tone-mapped SDR PNG output (`.hdrStillExport`) |

### Alignment, frame metrics, and automated QC scanners

| Method | Result |
| --- | --- |
| `solveAlignment(leader:follower:options:progress:)` / `resolveAlignmentSpan(leader:follower:leaderRange:anchors:options:)` | Hybrid audio/visual piecewise timeline alignment and manual anchor span refinement (`.autoAlignment`) |
| `computePSNR(_:_:domain:regionOfInterest:)` / `computeSSIM(_:_:domain:regionOfInterest:)` / `compareFrames(_:_:domain:regionOfInterest:)` | Chroma-aware PSNR, global SSIM, and absolute deltas with subsampling-aware ROI |
| `streamFrameDifferences(_:)` / `scanFrameDifferences(_:)` / `findFirstDifference(_:)` / `findNextDifference(_:after:)` | Pull-based aligned timeline difference scanning, drift detection, and anomaly navigation |
| `streamBlackAndDuplicateScan(_:)` / `scanBlackAndDuplicateFrames(_:)` | Range-aware black spans and exact or reference-relative near-duplicate runs |
| `streamMediaIntegrity(_:)` / `scanMediaIntegrity(_:)` | Container packet timing and optional decoder integrity audit |
| `streamHDRMetadataTimeline(_:)` / `scanHDRMetadataTimeline(_:)` | Static color transitions, Dolby Vision Level 1 and Level 5 spans, and HDR10+ scene windows |

**Importing `Foundation` alongside `PsychoFrame` (`TimelineAlignmentOptions`):** `Foundation` declares its own `AlignmentOptions` option set on macOS, and the `PsychoFrame` namespace enum shadows module-qualified type lookups. Whenever a host file imports both `Foundation` and `PsychoFrame`, use `TimelineAlignmentOptions` (a direct type alias for `AlignmentOptions`) when configuring `solveAlignment` or `resolveAlignmentSpan`.

### Audio PCM extraction and QC

| Method | Result |
| --- | --- |
| `extractWaveformPeaks(from:trackIndex:bucketCount:)` | Min, max and RMS buckets with track timing |
| `extractPCM(_:)` / `streamPCM(_:)` / `extractAudioProbe(source:at:duration:sampleRate:trackIndex:)` | Exact-PTS PCM buffers, streaming chunks, and short mono probes with single-trim priming provenance |
| `inspectAudio(_:configuration:)` | EBU R128 / ITU-R BS.1770-5 integrated, momentary, and short-term loudness, LRA, 4x true peak, and channel diagnostics |

### Subtitles, bitmap extraction, discs, and lossless exports

| Method | Result |
| --- | --- |
| `inspectASS(_:)` / `inspectASSBatch(_:)` | Off-clock 3-tier batch `libass` inspection, occlusion, clipping, strict private-font option (`allowSystemFontFallback`), and font diagnostics (`.assBatchInspection`) |
| `rasterizeASSBitmaps(_:)` | Pull-based transparent ASS RGBA rasterization (`.premultipliedRGBA8` or `.straightRGBA8`, active region clusters, exact event or rational frame-grid spans, and optional `allowSystemFontFallback: false`; `.assBatchInspection`) |
| `diffASSVisuals(_:)` / `compareASSVisuals(_:)` | Shared-renderer ASS revision visual regression diff (`.assBatchInspection`) |
| `extractBitmapSubtitles(_:)` / `extractAllBitmapSubtitles(_:)` | Pull-based PGS and DVD SPU bitmap extraction with forced flags and DVD palette provenance (`.bitmapSubtitleExtraction`) |
| `exportLosslessClip(from:range:to:progress:)` | Packet copy with possible keyframe lead-in |
| `probeDVDCSSLibrary(at:)` / `catalogDVD(at:dvdCSSLibraryPath:)` / `exportDVDTitleLossless(from:titleIndex:angle:chapterRange:to:dvdCSSLibraryPath:progress:)` | DVD CSS probe, title catalog, and lossless single-title or chapter-range export (GPL flavor) |
| `catalogBDMV(at:)` / `inspectBDMVPlaylistRemux(from:playlistID:angle:chapterRange:)` / `exportBDMVPlaylistLossless(from:playlistID:angle:chapterRange:to:progress:)` / `exportBDMVPlaylistLosslessWithReport(from:playlistID:angle:chapterRange:to:progress:)` | Blu-ray playlist catalog, pre-flight remux plan, and lossless MKV export with optional structured report (both flavors) |

Cancel the owning task and handle `CancellationError`. Reader jobs interrupt blocking reads. Breaking stream iteration stops further work. DVD cataloging checks cancellation on entry and can finish an in-progress scan.

## Integration rules of thumb

- Observe `PlaybackClock` only in a timecode or scrubber leaf to keep ticks out of parent and viewport redraws.
- Await `controller.teardown()` on document or window close. Moving a viewport alone keeps playback alive.
- Set `audioOutputEnabled: false` in headless tests.
- Pass a user-installed `libdvdcss` URL via `dvdCSSLibraryPath` on the configuration and DVD tools. `nil` checks standard paths. The library is never bundled or downloaded.
- Check `PsychoFrame.buildFlavor` before offering DVD tools. `.gpl` supports them and `.lgpl` omits them. For playback also check `config.isEnabled(.videoTSCatalog)`.
- Blu-ray tools work in both flavors. Offer them for decrypted folders only, and gate playback on `config.isEnabled(.bdmvCatalog)`.
- Store the HDR preference in the host and seed it with `PsychoFrameConfiguration(hdrOutputEnabled:)`. Show the toggle state from `hdrOutputMode`, which reports `.standardDynamicRange` for SDR media.
- The full API reference is the DocC catalog in `Sources/PsychoFrame/PsychoFrame.docc` (Xcode: Product > Build Documentation).
