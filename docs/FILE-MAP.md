# File Map

Keep new playback features in `Sources/PsychoFrame/`. Limit upstream changes in `ReelCore`, `ReelEngine` and `CReelDeps` to small hooks or visibility changes. Keep Placebo dependencies and the harness separate from playback products.
Skip `vendor/`, `build/` and `.build/`. Resolve filenames relative to each heading. For oversized files such as `PlaybackEngine.swift`, use `swift-lsp` to jump to definitions and references or inspect diagnostics.

## Package (./)
- `Package.swift` - Local M10A-2 `PsychoFramePlacebo` product only. SwiftPM 6.4.2 requires the binary even for a core-only consumer. Move to a companion package before v0.3.0.

## C bridge (Sources/CReelDeps/include/)
- `CReelDeps.h` - Vendored C imports including libavfilter graph, buffer source and sink APIs, Dolby Vision and HDR10+ side data

## Playback engine (Sources/ReelEngine/)
- `PlaybackEngine.swift` - `PlaybackEngine` (synchronizer clock, seek, tracks), `EngineCounters`
- `PlaybackEngine+Embedded.swift`, `PlaybackEngine+TimelineAudio.swift` - Embedded seams for PsychoFrame, `ExternalAudioInput`
- `Demuxer.swift`, `PacketStore.swift`, `SeekExecutor.swift` - `Demuxer`, reader `MediaSource`, `InputFormatOptions`, `Packet`, seek landing
- `Demuxer+BDMV.swift` - `PlayItemTimeline`, `PlayItemSplicer` (Blu-ray PlayItem trim, rebase and seek), `readFrame(into:)`
- `VTVideoDecoder.swift`, `SoftwareVideoDecoder.swift`, `SoftwareVideoDecoder+Native.swift` - VideoToolbox and libavcodec decode, raw fields and native YCbCr
- `VideoOutput.swift`, `VideoOutput+Overrides.swift` - `VideoOutput`, `PresentationOrderer`, color and display override seams
- `AudioDecoder.swift`, `AudioOutput.swift`, `AudioResampler.swift` - Audio decode and the renderer (silent unless the host enables output)
- `SubtitleDecoder.swift`, `SubtitleRenderer.swift`, `SubtitleTrackStore.swift` - `SubtitleTextEvent`, libass rendering, `SubtitleFonts`
- `BitmapSubtitles.swift`, `SubtitleCompositor.swift` - PGS, VobSub and DVB timelines, `SubtitleBitmap` compositing
- `ExternalSubtitleLoader.swift` - `ExternalSubtitleLoader.load` for `.srt`/`.ass`/`.vtt` sidecars (harness drops)
- `Deinterlacer.swift`, `HDRToneMapper.swift`, `DolbyVisionProbe.swift` - `FieldOrder`, GPU deinterlace, HDR tone mapping, Dolby Vision
- `ClipExporter.swift`, `FrameGrabber.swift`, `Thumbnail*.swift` - Stream-copy export, off-clock frames, keyframe thumbnails

## PsychoFrame (Sources/PsychoFrame/)
- `PsychoFrame.swift` - `PsychoFrame.version`, `buildFlavor`, `PsychoFrameCapability`, `PsychoFrameConfiguration`
- `PsychoFrameController.swift` - `PsychoFrameController` (`@Observable`) for load, play, pause, rate, volume, tracks
- `PsychoFrameController+Seeking.swift` - `seek(bySeconds:)`, `seekToKeyframe(direction:)`, `seekCoalesced(to:exact:)`
- `PsychoFrameController+FrameTap.swift` - `stepFrame(by:)`, `currentFrameSnapshot()`, `bufferedFrames(around:radius:)`
- `PsychoFrameController+Subtitles.swift` - `setLiveASSOverride`, `registerFonts`, `selectSubtitleTrack`, `setSubtitleVisibility`
- `PsychoFrameController+Viewport.swift`, `ViewportGeometry.swift` - `teardown()`, `CropMode`, `AspectMode`, `ViewportDisplayPolicy`, `ViewportTransform`
- `PsychoFrameViewport.swift`, `SubtitleOverlayHost.swift` - Chromeless SwiftUI viewport and SDR subtitle layer
- `PlaybackClock.swift`, `RationalTime.swift`, `VideoPacketIndex.swift` - `PlaybackClock.times(every:)`, exact PTS, packet size, picture type, timestamp provenance, frame and keyframe lookup
- `GOPRingBuffer.swift`, `TappedVideoFrame.swift`, `FrameCapture.swift` - GOP cache, zero-copy frame tap, `captureFrame(atMs:includeSubtitles:)`
- `VideoMetadata.swift`, `PlaybackTelemetry.swift`, `ColorOverride.swift` - `FrameMetadata`, `ActivePipelineInfo`, `PlaybackDiagnostics`, `ColorOverride`
- `FrameIdentity.swift`, `ProcessingProvenance.swift` - `FrameIdentity`, source fields, timestamp confidence, `ProcessingProvenance`, `MeasurementDomain`
- `CapabilityStatus.swift`, `ResourceBudget.swift` - `CapabilityReport`, typed availability, `ResourceBudgetConfiguration`, `ResourceBudgetCoordinator`
- `VideoMetadata.swift`, `ColorOverride.swift` - Six-field `ColorMetadata`, `ColorMetadataProvenance`, chroma siting, field order and geometry
- `DolbyVisionMetadata.swift` - Owned RPU, NLQ, Level 1 and 5, `DolbyVisionProcessingStage`, `HDR10PlusMetadata` and FFmpeg copies
- `SoftwareVideoFrame.swift`, `HostPixelBufferInput.swift` - Owned planes, all-plane SHA-256, still storage validation and linear luminance
- `SourceTransform.swift`, `VideoFilterPipeline.swift` - Rational retiming, bwdif, split high-depth fieldmatch, decimation, zscale and source field tracing
- `FrameExtractor.swift`, `FrameCapture.swift` - Pull-based off-clock batches, GOP seeking, shared index, libdav1d film grain and cancellation
- `MetalFrameTap.swift`, `TappedVideoFrame.swift`, `PlaybackTelemetry.swift` - `TappedFrameDescriptor`, `TappedMetalFrame`, video queue, native texture ownership and `DecoderPolicy.hardwarePlayRawPause` refinement
- `TimelineAlignment.swift`, `PlaybackComparison.swift` - `ComparisonOffset`, `TimelineAlignment`, `AlignmentSegment`, frame matching, `ReferenceComparisonPairer`, `stepBoth` and `seekBoth`
- `FrameMetrics.swift` - `FrameMetricResult`, vDSP domain conversions, sample-weighted PSNR and global SSIM
- `VisualScanner.swift` - Single-pass scene cuts, gradient and Sobel signatures and active area estimates
- `Timecode.swift` - `RationalFrameRate`, `Timecode`, SMPTE drop-frame and container offsets
- `HDROutput.swift` - `hdrOutputEnabled` layer hook with `HDROutputMode`, `HDROutputLayerPolicy` (EDR on, SDR tone map off)
- `PlaybackRange.swift`, `PlaybackComparison.swift`, `TimelineAudio.swift` - `playRange`, A/B source swap, external audio, peaks, step bursts
- `LiveASSEngine.swift`, `SubtitleTypes.swift`, `EmbeddedSubtitleStream.swift` - Per-player libass, `LiveASSSlot`, `RenderedSubtitleRect`
- `DVDTypes.swift`, `DVDSelection.swift`, `DVDSourceProvider.swift` - `DVDCatalog`, `DVDFolderResolver.resolve`, `ResolvedMediaSelection`
- `DVDTitleExporter.swift`, `LosslessClip.swift`, `MediaProber.swift` - `exportDVDTitleLossless`, `exportLosslessClip`, `PsychoFrameTools.probe`
- `BDMVTypes.swift`, `BDMVSourceProvider.swift`, `BDMVSelection.swift` - `BDMVCatalog`, MPLS/CLPI parsers, `FolderBDMVSourceProvider`, `selectingPlaylist`, `catalogBDMV`
- `BDMVPlaylistExporter.swift` - `exportBDMVPlaylistLossless` (MKV, LPCM rewrap, PGS merge). Format notes in `docs/reference/bdmv.md`
- `PsychoFrame.docc/` - DocC landing page `PsychoFrame.md`, controller topics and four articles. Every public symbol has `///` docs

## Placebo spike (Sources/)
- `CPsychoFramePlacebo/Spike.c`, `CPsychoFramePlacebo/include/CPsychoFramePlacebo.h` - Private Vulkan instance, libplacebo dispatch, staging, formats and timing
- `PsychoFramePlacebo/PlaceboSpikeRenderer.swift`, `RampProof.swift` - Isolated actor, Sendable samples, precision controls, Metal and PNG proof

## Harness package (Examples/PsychoFrameHarness/)
- `Package.swift`, `.swiftlint.yml` - Separate package (testing and inspection only), child lint config. The root manifest never references it

## Harness (Examples/PsychoFrameHarness/Sources/PsychoFrameHarness/)
- `Entry.swift` - `Entry.main` handles `--self-test`, `--smoke-test`, `--snapshot`, `--placebo-spike`, else the window
- `HarnessApp.swift` - `HarnessApp`, `HarnessDelegate` (Open With, About), `HarnessCommands` menus
- `Session.swift` - `Session`, `EngineOptions`, `InspectorTab`, DVD title and BDMV playlist, angle and export
- `Workspace.swift`, `TopBar.swift`, `TransportBar.swift` - Stage (double-click full screen, drag pan), `Guides`, `HarnessGlass`, `TopBar`, `TransportBar`, leaf `ClockReadout` and `Playhead`
- `HoverHelp.swift`, `PillPicker.swift`, `HelpCatalog.swift` - `hoverHelp(_:)`, `hoverHelpRegion(_:)`, `HoverTipLayout` (no-cover placement), `PillPicker` and `PillStyle` states, every `HoverTip`
- `Inspector.swift` - Picture (HDR, geometry, color), Tracks, Disc (DVD and BDMV browsers) and Telemetry panes
- `Shortcuts.swift`, `SidecarSubtitle.swift` - `PlayerShortcut`, focus-safe `KeyRouter`, sidecar to ASS conversion
- `Verification.swift`, `Snapshots.swift`, `Fixtures.swift` - Headless checks, offscreen snapshots, synthetic media
- `PlaceboSpike.swift` - Headless `--placebo-spike`, `--deband-hash-only`

## Build and release scripts (scripts/)
- `deps.sh`, `package-xcframework.sh` - `deps-0.3.0` static arm64 FFmpeg, zimg and libass, filter and SUP symbol checks, `PsychoFrameDeps.xcframework`
- `placebo-deps.sh`, `package-placebo-xcframework.sh` - Local SDK extraction and separate native framework
- `prepare-release-manifest.sh` - Pins `.binaryTarget` URL and checksum for new or reused assets (see `docs/RELEASING.md`)
- `upstream-triage.sh` - Monthly `sdusteric/reel` triage and the merge gate commands
- `package-harness-app.sh` - Builds `build/PsychoFrameHarness.app` (Info.plist, `.icns`, ad-hoc seal)
- `check.sh`, `accept.sh`, `bundle.sh`, `release.sh`, `shots.sh` - Upstream Reel app gates. Skip these scripts for Psycho Frame

## CI (.github/workflows/)
- `build-deps-xcframework.yml` - Manual GPL and LGPL builds, artifact checks and optional `deps-X.Y.Z` publication. Separate SwiftPM tagging in `docs/RELEASING.md`

## Feature tests (Tests/PsychoFrameTests/)
- `SyntheticDVDFixture.swift`, `SyntheticBDMVFixture.swift` - Fixtures shared with the harness. This directory contains Swift Testing suites per feature
- `DepsFilterCapabilitiesTests.swift` - Flavor-specific filter lookup, PGS/DVD and SUP, zscale RGB and 10-bit fieldmatch graphs
- `SourceTransformTests.swift`, `FrameExtractorTests.swift` - Synthetic H.264 I_PCM clips, rational timing, 10-bit IVTC, batch work, zscale and visual references
- `DualMetalTapTests.swift`, `HybridDecodeTests.swift` - Metal plane layout, capability gate, raw refinement and supersession
- `ComparisonSyncTests.swift`, `FrameMetricsTests.swift` - Offset mapping, stale pair rejection, indexed dual transport and analytical metrics
- `TimecodeTests.swift`, `PacketIndexExtensionTests.swift` - Exact timecode labels, offsets and demux timestamp fallbacks
- `ColorAndDolbyVisionTests.swift`, `SoftwareFrameAndIdentityTests.swift` - Synthetic HDR side data, still inputs, provenance, planes, capability gates and shared eviction

## Placebo and upstream tests (Tests/)
- `PsychoFramePlaceboTests/PlaceboSpikeTests.swift` - Synthetic GPU checks including a child-process digest
- `ReelCoreTests/`, `ReelEngineTests/` - Upstream suites. Run `ReelEngineTests` only for engine changes
- `ReelTests/`, `ReelUITests/` - Upstream app tests, outside the manifest
