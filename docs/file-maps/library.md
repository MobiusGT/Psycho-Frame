# Library file map

[Root index](../FILE-MAP.md)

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
- `HDRColorMath.swift` - Shared PQ, HLG, BT.2390, RGB primary conversions, packed and planar sample access
- `StillImageDecoder.swift` - Bounded ImageIO and PNG decode, profile, gain map, EXIF and owned frame conversion
- `HDRStillExporter.swift` - Opt-in PNG Third Edition encoder, shared cICP, mDCV and cLLI coding
- `HDRColorSampler.swift`, `PsychoFrameController.swift` - Display coordinates, region averages, off-clock and current frame color sampling
- `SourceTransform.swift`, `VideoFilterPipeline.swift` - Rational retiming, bwdif, split high-depth fieldmatch, decimation, zscale and source field tracing
- `FrameExtractor.swift`, `FrameCapture.swift` - Pull-based off-clock batches, GOP seeking, shared index, libdav1d film grain and cancellation
- `MetalFrameTap.swift`, `TappedVideoFrame.swift`, `PlaybackTelemetry.swift` - `TappedFrameDescriptor`, `TappedMetalFrame`, video queue, native texture ownership and `DecoderPolicy.hardwarePlayRawPause` refinement
- `TimelineAlignment.swift`, `PlaybackComparison.swift` - `ComparisonOffset`, `TimelineAlignment`, `AlignmentSegment`, frame matching, `ReferenceComparisonPairer`, `stepBoth` and `seekBoth`
- `AlignmentProbes.swift` - Indexed, off-clock Y-plane windows with `extractLumaThumbnails` and `LumaThumbnail`
- `AlignmentSolver.swift`, `TimelineAlignment.swift` - `solveAlignment`, `resolveAlignmentSpan`, FFT speed search, visual sequence matching, options, anchors and diagnostics
- `FrameMetrics.swift` - `FrameMetricResult`, vDSP domain conversions, sample-weighted PSNR and global SSIM
- `VisualScanner.swift` - Single-pass scene cuts, gradient and Sobel signatures and active area estimates
- `Timecode.swift` - `RationalFrameRate`, `Timecode`, SMPTE drop-frame and container offsets
- `HDROutput.swift` - `hdrOutputEnabled` layer hook with `HDROutputMode`, `HDROutputLayerPolicy` (EDR on, SDR tone map off)
- `PlaybackRange.swift`, `PlaybackComparison.swift`, `TimelineAudio.swift` - `playRange`, A/B source swap, external audio, peaks, step bursts
- `TimelineThumbnail.swift` - Pull-based thumbnail strip and reader cancellation
- `AudioWaveform.swift` - `AudioReader`, shared sample timestamps and `AudioWaveformPeaks`
- `PCMExtraction.swift` - `PCMExtractionRequest`, `extractPCM`, `streamPCM`, `extractAudioProbe`, placement and timing provenance
- `AudioQC.swift` - `AudioQCAccumulator`, `inspectAudio`, EBU R128, true peak and channel inspection
- `LiveASSEngine.swift`, `SubtitleTypes.swift`, `EmbeddedSubtitleStream.swift` - Per-player libass, `LiveASSSlot`, `RenderedSubtitleRect`
- `ASSBatchInspector.swift` - Pull-based libass inspection, isolated and composed ink, occlusion, font diagnostics and optional video compositing
- `SubtitleVisualDiff.swift` - Shared-renderer ASS revision comparison, connected regions, layout classification and summary
- `DVDTypes.swift`, `DVDSelection.swift`, `DVDSourceProvider.swift` - `DVDCatalog`, `DVDFolderResolver.resolve`, `ResolvedMediaSelection`
- `DVDTitleExporter.swift`, `LosslessClip.swift`, `MediaProber.swift` - `exportDVDTitleLossless`, `exportLosslessClip`, `PsychoFrameTools.probe`
- `BDMVTypes.swift`, `BDMVSourceProvider.swift`, `BDMVSelection.swift` - `BDMVCatalog`, MPLS/CLPI parsers, `FolderBDMVSourceProvider`, `selectingPlaylist`, `catalogBDMV`
- `BitmapSubtitleExtractor.swift`, `SubtitleDecoder.swift` - Pull-based PGS and DVD SPU extraction, forced objects, display bounds and DVD palettes. `MediaProber.swift` accepts standalone SUP
- `BDMVPlaylistExporter.swift`, `BDMVTypes.swift` - `inspectBDMVPlaylistRemux`, `exportBDMVPlaylistLossless` and `exportBDMVPlaylistLosslessWithReport` (MKV, LPCM rewrap, PGS merge). Format notes in `docs/reference/bdmv.md`
- `PsychoFrame.docc/` - DocC landing page `PsychoFrame.md`, controller topics and four articles. Every public symbol has `///` docs
