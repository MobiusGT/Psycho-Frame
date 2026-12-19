# File Map

Jump table for agents: find the owning file here, then navigate by symbol (`swift-lsp`). Upstream layers
(`ReelCore`, `ReelEngine`, `CReelDeps`) take surgical seams only; Psycho Frame code is additive.

| Layer | File Path | Key Symbols / Responsibilities |
| --- | --- | --- |
| CReelDeps | `Sources/CReelDeps/include/CReelDeps.h` | Vendored C imports including libavfilter graph, buffer source and sink APIs, Dolby Vision and HDR10+ side data |
| ReelEngine | `Sources/ReelEngine/PlaybackEngine.swift` | `PlaybackEngine` (synchronizer clock, seek, tracks), `EngineCounters` |
| ReelEngine | `Sources/ReelEngine/PlaybackEngine+Embedded.swift`, `+TimelineAudio.swift` | Embedded seams for PsychoFrame, `ExternalAudioInput` |
| ReelEngine | `Sources/ReelEngine/Demuxer.swift`, `PacketStore.swift`, `SeekExecutor.swift` | `Demuxer`, reader `MediaSource`, `InputFormatOptions`, `Packet`, seek landing |
| ReelEngine | `Sources/ReelEngine/Demuxer+BDMV.swift` | `PlayItemTimeline`, `PlayItemSplicer` (Blu-ray PlayItem trim, rebase and seek), `readFrame(into:)` |
| ReelEngine | `Sources/ReelEngine/VTVideoDecoder.swift`, `SoftwareVideoDecoder.swift`, `+Native.swift` | VideoToolbox and libavcodec decode, raw fields and native YCbCr |
| ReelEngine | `Sources/ReelEngine/VideoOutput.swift`, `VideoOutput+Overrides.swift` | `VideoOutput`, `PresentationOrderer`, color and display override seams |
| ReelEngine | `Sources/ReelEngine/AudioDecoder.swift`, `AudioOutput.swift`, `AudioResampler.swift` | Audio decode and the renderer (silent unless the host enables output) |
| ReelEngine | `Sources/ReelEngine/SubtitleDecoder.swift`, `SubtitleRenderer.swift`, `SubtitleTrackStore.swift` | `SubtitleTextEvent`, libass rendering, `SubtitleFonts` |
| ReelEngine | `Sources/ReelEngine/BitmapSubtitles.swift`, `SubtitleCompositor.swift` | PGS, VobSub and DVB timelines, `SubtitleBitmap` compositing |
| ReelEngine | `Sources/ReelEngine/ExternalSubtitleLoader.swift` | `ExternalSubtitleLoader.load` for `.srt`/`.ass`/`.vtt` sidecars (harness drops) |
| ReelEngine | `Sources/ReelEngine/Deinterlacer.swift`, `HDRToneMapper.swift`, `DolbyVisionProbe.swift` | `FieldOrder`, GPU deinterlace, HDR tone mapping, Dolby Vision |
| ReelEngine | `Sources/ReelEngine/ClipExporter.swift`, `FrameGrabber.swift`, `Thumbnail*.swift` | Stream-copy export, off-clock frames, keyframe thumbnails |
| PsychoFrame | `Sources/PsychoFrame/PsychoFrame.swift` | `PsychoFrame.version`, `buildFlavor`, `PsychoFrameCapability`, `PsychoFrameConfiguration` |
| PsychoFrame | `Sources/PsychoFrame/PsychoFrameController.swift` | `PsychoFrameController` (`@Observable`): load, play, pause, rate, volume, tracks |
| PsychoFrame | `Sources/PsychoFrame/PsychoFrameController+Seeking.swift` | `seek(bySeconds:)`, `seekToKeyframe(direction:)`, `seekCoalesced(to:exact:)` |
| PsychoFrame | `Sources/PsychoFrame/PsychoFrameController+FrameTap.swift` | `stepFrame(by:)`, `currentFrameSnapshot()`, `bufferedFrames(around:radius:)` |
| PsychoFrame | `Sources/PsychoFrame/PsychoFrameController+Subtitles.swift` | `setLiveASSOverride`, `registerFonts`, `selectSubtitleTrack`, `setSubtitleVisibility` |
| PsychoFrame | `Sources/PsychoFrame/PsychoFrameController+Viewport.swift`, `ViewportGeometry.swift` | `teardown()`, `CropMode`, `AspectMode`, `ViewportDisplayPolicy`, `ViewportTransform` |
| PsychoFrame | `Sources/PsychoFrame/PsychoFrameViewport.swift`, `SubtitleOverlayHost.swift` | Chromeless SwiftUI viewport and SDR subtitle layer |
| PsychoFrame | `Sources/PsychoFrame/PlaybackClock.swift`, `RationalTime.swift`, `VideoPacketIndex.swift` | `PlaybackClock.times(every:)`, exact PTS, packet size, picture type, timestamp provenance, frame and keyframe lookup |
| PsychoFrame | `Sources/PsychoFrame/GOPRingBuffer.swift`, `TappedVideoFrame.swift`, `FrameCapture.swift` | GOP cache, zero-copy frame tap, `captureFrame(atMs:includeSubtitles:)` |
| PsychoFrame | `Sources/PsychoFrame/VideoMetadata.swift`, `PlaybackTelemetry.swift`, `ColorOverride.swift` | `FrameMetadata`, `ActivePipelineInfo`, `PlaybackDiagnostics`, `ColorOverride` |
| PsychoFrame | `Sources/PsychoFrame/FrameIdentity.swift`, `ProcessingProvenance.swift` | `FrameIdentity`, source fields, timestamp confidence, `ProcessingProvenance`, `MeasurementDomain` |
| PsychoFrame | `Sources/PsychoFrame/CapabilityStatus.swift`, `ResourceBudget.swift` | `CapabilityReport`, typed availability, `ResourceBudgetConfiguration`, `ResourceBudgetCoordinator` |
| PsychoFrame | `Sources/PsychoFrame/VideoMetadata.swift`, `ColorOverride.swift` | Six-field `ColorMetadata`, `ColorMetadataProvenance`, chroma siting, field order and geometry |
| PsychoFrame | `Sources/PsychoFrame/DolbyVisionMetadata.swift` | Owned RPU, NLQ, Level 1 and 5, `DolbyVisionProcessingStage`, `HDR10PlusMetadata` and FFmpeg copies |
| PsychoFrame | `Sources/PsychoFrame/SoftwareVideoFrame.swift`, `HostPixelBufferInput.swift` | Owned planes, all-plane SHA-256, still storage validation and linear luminance |
| PsychoFrame | `Sources/PsychoFrame/SourceTransform.swift`, `VideoFilterPipeline.swift` | Rational retiming, bwdif, split high-depth fieldmatch, decimation, zscale and source field tracing |
| PsychoFrame | `Sources/PsychoFrame/FrameExtractor.swift`, `FrameCapture.swift` | Pull-based off-clock batches, GOP seeking, shared index, libdav1d film grain and cancellation |
| PsychoFrame | `Sources/PsychoFrame/MetalFrameTap.swift`, `TappedVideoFrame.swift`, `PlaybackTelemetry.swift` | `TappedFrameDescriptor`, `TappedMetalFrame`, video queue, native texture ownership and `DecoderPolicy.hardwarePlayRawPause` refinement |
| PsychoFrame | `Sources/PsychoFrame/TimelineAlignment.swift`, `PlaybackComparison.swift` | `ComparisonOffset`, `TimelineAlignment`, `AlignmentSegment`, frame matching, `ReferenceComparisonPairer`, `stepBoth` and `seekBoth` |
| PsychoFrame | `Sources/PsychoFrame/FrameMetrics.swift` | `FrameMetricResult`, vDSP domain conversions, sample-weighted PSNR and global SSIM |
| PsychoFrame | `Sources/PsychoFrame/VisualScanner.swift` | Single-pass scene cuts, gradient and Sobel signatures and active area estimates |
| PsychoFrame | `Sources/PsychoFrame/Timecode.swift` | `RationalFrameRate`, `Timecode`, SMPTE drop-frame and container offsets |
| PsychoFrame | `Sources/PsychoFrame/HDROutput.swift` | `hdrOutputEnabled` layer seam: `HDROutputMode`, `HDROutputLayerPolicy` (EDR on, SDR tone map off) |
| PsychoFrame | `Sources/PsychoFrame/PlaybackRange.swift`, `PlaybackComparison.swift`, `TimelineAudio.swift` | `playRange`, A/B source swap, external audio, peaks, step bursts |
| PsychoFrame | `Sources/PsychoFrame/LiveASSEngine.swift`, `SubtitleTypes.swift`, `EmbeddedSubtitleStream.swift` | Per-player libass, `LiveASSSlot`, `RenderedSubtitleRect` |
| PsychoFrame | `Sources/PsychoFrame/DVDTypes.swift`, `DVDSelection.swift`, `DVDSourceProvider.swift` | `DVDCatalog`, `DVDFolderResolver.resolve`, `ResolvedMediaSelection` |
| PsychoFrame | `Sources/PsychoFrame/DVDTitleExporter.swift`, `LosslessClip.swift`, `MediaProber.swift` | `exportDVDTitleLossless`, `exportLosslessClip`, `PsychoFrameTools.probe` |
| PsychoFrame | `Sources/PsychoFrame/BDMVTypes.swift`, `BDMVSourceProvider.swift`, `BDMVSelection.swift` | `BDMVCatalog`, MPLS/CLPI parsers, `FolderBDMVSourceProvider`, `selectingPlaylist`, `catalogBDMV` |
| PsychoFrame | `Sources/PsychoFrame/BDMVPlaylistExporter.swift` | `exportBDMVPlaylistLossless` (MKV, LPCM rewrap, PGS merge); format notes in `docs/reference/bdmv.md` |
| DocC | `Sources/PsychoFrame/PsychoFrame.docc/` | Landing `PsychoFrame.md`, controller topics and four articles; every public symbol has `///` docs |
| Placebo | `Package.swift` | Local M10A-2 product only. SwiftPM 6.4.2 requires the binary even for a core-only consumer. Move to a companion package before v0.3.0. |
| Placebo | `Sources/CPsychoFramePlacebo/Spike.c`, `Sources/CPsychoFramePlacebo/include/CPsychoFramePlacebo.h` | Private Vulkan instance, libplacebo dispatch, staging, formats and timing |
| Placebo | `Sources/PsychoFramePlacebo/PlaceboSpikeRenderer.swift`, `RampProof.swift` | Isolated actor, Sendable samples, precision controls, Metal and PNG proof |
| Placebo | `scripts/placebo-deps.sh`, `scripts/package-placebo-xcframework.sh` | Local SDK extraction and separate native framework |
| Tests | `Tests/PsychoFramePlaceboTests/PlaceboSpikeTests.swift` | Synthetic GPU checks including a child-process digest |
| Harness | `Examples/PsychoFrameHarness/Sources/PsychoFrameHarness/PlaceboSpike.swift` | Headless `--placebo-spike`, `--deband-hash-only` |
| Harness | `Examples/PsychoFrameHarness/Package.swift`, `.swiftlint.yml` | Separate package (testing and inspection only), child lint config; root manifest never references it |
| Harness | `.../Sources/PsychoFrameHarness/Entry.swift` | `Entry.main`: `--self-test`, `--smoke-test`, `--snapshot`, `--placebo-spike`, else the window |
| Harness | `.../Sources/PsychoFrameHarness/HarnessApp.swift` | `HarnessApp`, `HarnessDelegate` (Open With, About), `HarnessCommands` menus |
| Harness | `.../Sources/PsychoFrameHarness/Session.swift` | `Session`, `EngineOptions`, `InspectorTab`, DVD title and BDMV playlist, angle and export |
| Harness | `.../Sources/PsychoFrameHarness/Workspace.swift`, `TopBar.swift`, `TransportBar.swift` | Stage (double-click full screen, drag pan), `Guides`, `HarnessGlass`, `TopBar`, `TransportBar`, leaf `ClockReadout` and `Playhead` |
| Harness | `.../Sources/PsychoFrameHarness/HoverHelp.swift`, `PillPicker.swift`, `HelpCatalog.swift` | `hoverHelp(_:)`, `hoverHelpRegion(_:)`, `HoverTipLayout` (no-cover placement), `PillPicker` and `PillStyle` states, every `HoverTip` |
| Harness | `.../Sources/PsychoFrameHarness/Inspector.swift` | Picture (HDR, geometry, color), Tracks, Disc (DVD and BDMV browsers) and Telemetry panes |
| Harness | `.../Sources/PsychoFrameHarness/Shortcuts.swift`, `SidecarSubtitle.swift` | `PlayerShortcut`, focus-safe `KeyRouter`, sidecar to ASS conversion |
| Harness | `.../Sources/PsychoFrameHarness/Verification.swift`, `Snapshots.swift`, `Fixtures.swift` | Headless checks, offscreen snapshots, synthetic media |
| scripts | `scripts/deps.sh`, `scripts/package-xcframework.sh` | `deps-0.3.0` static arm64 FFmpeg, zimg and libass, filter and SUP symbol checks, `PsychoFrameDeps.xcframework` |
| CI | `.github/workflows/build-deps-xcframework.yml` | Manual GPL and LGPL builds, artifact checks and optional `deps-X.Y.Z` publication. Separate SwiftPM tagging in `docs/RELEASING.md` |
| scripts | `scripts/prepare-release-manifest.sh` | Pins `.binaryTarget` URL and checksum for new or reused assets (see `docs/RELEASING.md`) |
| scripts | `scripts/upstream-triage.sh` | Monthly `sdusteric/reel` triage and the merge gate commands |
| scripts | `scripts/package-harness-app.sh` | Builds `build/PsychoFrameHarness.app` (Info.plist, `.icns`, ad-hoc seal) |
| scripts | `scripts/check.sh`, `accept.sh`, `bundle.sh`, `release.sh`, `shots.sh` | Upstream Reel app gates; skipped paths, not part of Psycho Frame |
| Tests | `Tests/PsychoFrameTests/DepsFilterCapabilitiesTests.swift` | Flavor-specific filter lookup, PGS/DVD and SUP, zscale RGB and 10-bit fieldmatch graphs |
| Tests | `Tests/PsychoFrameTests/SourceTransformTests.swift`, `FrameExtractorTests.swift` | Synthetic H.264 I_PCM clips, rational timing, 10-bit IVTC, batch work, zscale and visual references |
| Tests | `Tests/PsychoFrameTests/DualMetalTapTests.swift`, `HybridDecodeTests.swift` | Metal plane layout, capability gate, raw refinement and supersession |
| Tests | `Tests/PsychoFrameTests/ComparisonSyncTests.swift`, `FrameMetricsTests.swift` | Offset mapping, stale pair rejection, indexed dual transport and analytical metrics |
| Tests | `Tests/PsychoFrameTests/TimecodeTests.swift`, `PacketIndexExtensionTests.swift` | Exact timecode labels, offsets and demux timestamp fallbacks |
| Tests | `Tests/PsychoFrameTests/ColorAndDolbyVisionTests.swift`, `SoftwareFrameAndIdentityTests.swift` | Synthetic HDR side data, still inputs, provenance, planes, capability gates and shared eviction |
| Tests | `Tests/PsychoFrameTests/` | Swift Testing suites per feature; `SyntheticDVDFixture.swift` and `SyntheticBDMVFixture.swift` are shared with the harness |
| Tests | `Tests/ReelCoreTests/`, `Tests/ReelEngineTests/` | Upstream suites; run ReelEngineTests only for engine changes |
| Tests | `Tests/ReelTests/`, `Tests/ReelUITests/` | Upstream app tests, outside the manifest |
