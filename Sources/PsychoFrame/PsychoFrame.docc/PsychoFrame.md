# ``PsychoFrame``

Chromeless video playback, subtitle rendering, HDR analysis, comparison, and frame inspection for macOS apps.

## Overview

Psycho Frame is an embeddable Swift package for macOS 27 and later on Apple Silicon. It demuxes and
decodes with FFmpeg and VideoToolbox, presents frames through `AVSampleBufferDisplayLayer`, and uses
`AVSampleBufferRenderSynchronizer` as the clock. It draws only video and subtitles: the host app owns
every control, menu, and window.

A ``PsychoFrameController`` plays one source at a time and is shown by one ``PsychoFrameViewport``.
Each controller is isolated, with its own clock, renderer, `libass` instance, and caches, and it writes
nothing to disk. System media controls, Picture-in-Picture, and display sleep assertions stay off unless
the host opts in.

Inspection, alignment, scope, still-export, and batch-subtitle capabilities are opt-in through
``PsychoFrameCapability`` in ``PsychoFrameConfiguration``. A capability that is not enabled starts no
task, timer, cache, Metal pipeline, or extra decode pass.

## Topics

### Essentials

- <doc:HostIntegration>
- ``PsychoFrameController``
- ``PsychoFrameViewport``
- ``PsychoFrameConfiguration``
- ``PsychoFrameCapability``
- ``PlaybackClock``
- ``CapabilityReport``
- ``CapabilityAvailabilityState``
- ``CapabilityStatusReason``
- ``ResourceBudgetCoordinator``
- ``ResourceBudgetConfiguration``
- ``ResourceBudgetSnapshot``
- ``ResourceKind``
- ``MemoryPressurePolicy``

### Sources, probing, and caching

- ``MediaSource``
- ``ResolvedMediaSelection``
- ``DVDFolderResolver``
- ``PsychoFrameTools``
- ``MediaProber``
- ``MediaProbeResult``
- ``MediaTrack``
- ``TrackInfo``
- ``MediaChapter``
- ``PixelCrop``
- ``StreamID``
- ``VideoPacketIndex``
- ``VideoPacketEntry``
- ``VideoPacketIndexer``
- ``KeyframeSearchDirection``
- ``PacketIndexCache``
- ``PacketIndexCacheOptions``
- ``PacketIndexFingerprintMode``
- ``MediaSourceFingerprint``
- ``PacketIndexCacheStatistics``
- ``CachedVideoPacketIndex``
- ``RationalTime``
- ``Rational``
- ``RationalFrameRate``
- ``Timecode``

### Decode and audio policies

- ``DecoderPolicy``
- ``DecodePolicy``
- ``AV1FilmGrainPolicy``
- ``DeinterlaceMode``
- ``AudioTimePitchPolicy``
- ``SlowMotionAudioPolicy``
- ``EmbeddedSubtitlePolicy``

### Picture geometry and provenance

- ``ViewportDisplayPolicy``
- ``CropMode``
- ``AspectMode``
- ``ScalingFilter``
- ``ViewportTransform``
- ``ViewportGeometry``
- ``VideoGeometry``
- ``VideoSize``
- ``RationalSize``
- ``DisplayTransform``
- ``VideoCropRect``
- ``FrameIdentity``
- ``ActiveDecodePath``
- ``TimestampProvenance``
- ``TimingConfidence``
- ``VideoPictureType``
- ``SourceField``
- ``ContributingFrameReference``
- ``ProcessingProvenance``
- ``ProcessingSource``
- ``ProcessingDecode``
- ``ProcessingSteps``
- ``ProcessingPrecision``
- ``ProcessingEnvironment``
- ``ProcessingResult``
- ``MeasurementDomain``

### Frame inspection, transforms, and Metal

- <doc:FrameInspectionAndMetal>
- ``TappedVideoFrame``
- ``TappedMetalFrame``
- ``TappedFrameDescriptor``
- ``MetalFrameTap``
- ``MetalFrameTapError``
- ``FrameMetadata``
- ``GOPRingBufferStats``
- ``SoftwareVideoFrame``
- ``SoftwarePlaneDescriptor``
- ``SampleBitAlignment``
- ``ChromaSubsampling``
- ``FrameExtractor``
- ``FrameExtractorConfiguration``
- ``FrameExtractionRequest``
- ``FrameExtractionTarget``
- ``ExtractedFrameResult``
- ``FrameExtractionStatistics``
- ``FrameExtractionError``
- ``SourceTransform``
- ``FieldParity``
- ``BWDIFConfiguration``
- ``IVTCConfiguration``
- ``MixedCadencePolicy``
- ``ZScaleOutputOptions``
- ``ZScaleKernel``
- ``ZScaleDither``

### Video scopes

- ``VideoScopeEngine``
- ``VideoScopeRequest``
- ``VideoScopeKind``
- ``VideoScopes``
- ``VideoScopePixelProbe``
- ``VideoScopeFalseColorHeatmap``
- ``FalseColorZone``
- ``VideoScopeWaveform``
- ``VideoScopeParade``
- ``VideoScopeVectorscope``
- ``VectorscopeGraticuleTarget``
- ``VideoScopeHistogram``
- ``VideoScopeChannel``

### Color, HDR, and still images

- <doc:HDRColorAndAudioAnalysis>
- ``ColorOverride``
- ``ColorMetadata``
- ``ColorMetadataProvenance``
- ``YCbCrMatrixKind``
- ``ChromaLocation``
- ``VideoFieldOrder``
- ``HDROutputMode``
- ``HDROutputLayerPolicy``
- ``HLGDisplayAssumptions``
- ``DolbyVisionMetadata``
- ``DolbyVisionProcessingStage``
- ``DolbyVisionRPUHeader``
- ``DolbyVisionColorMetadata``
- ``DolbyVisionNLQParameters``
- ``DolbyVisionReshapingCurve``
- ``DolbyVisionDataMapping``
- ``DolbyVisionLevel1Metadata``
- ``DolbyVisionLevel5Metadata``
- ``HDR10PlusMetadata``
- ``HDR10PlusWindow``
- ``ColorSampleOptions``
- ``ColorSampleRadius``
- ``ColorSamplingSpace``
- ``ColorAveragingMode``
- ``SDRReferenceSRGB``
- ``SampledFrameColor``
- ``HostPixelBufferInput``
- ``HostPixelStorage``
- ``LinearLuminanceScale``
- ``ImageOrientation``
- ``AlphaMode``
- ``PixelBufferError``
- ``StillImageDecodeOptions``
- ``DecodedStillImage``
- ``ICCProfileInfo``
- ``HDRGainMapInfo``
- ``HDRStillExportOptions``
- ``HDRStillExportMode``
- ``HDRStillExportResult``
- ``StillPNGExportBitDepth``
- ``PNGColorInformation``
- ``PNGContentLightLevelPolicy``
- ``MasteringDisplayVolume``
- ``ContentLightLevelInfo``
- ``StillImageError``

### Comparison, alignment, and scanners

- <doc:ComparisonAndAlignment>
- ``ComparisonOffset``
- ``TimelineAlignment``
- ``AlignmentSegment``
- ``AlignmentSegmentKind``
- ``FollowerPosition``
- ``FrameMatchPolicy``
- ``UnequalFrameRatePolicy``
- ``ComparisonSyncToken``
- ``ComparisonSlot``
- ``ComparisonFailure``
- ``ReferenceComparisonResult``
- ``ReferenceComparisonPairer``
- ``TimelineAlignmentOptions``
- ``AlignmentOptions``
- ``AlignmentAnchor``
- ``AlignmentCandidate``
- ``AlignmentProbeDiagnostic``
- ``AlignmentProgress``
- ``AlignmentError``
- ``LumaThumbnail``
- ``FrameMetricResult``
- ``FramePlaneMetrics``
- ``RegionOfInterest``
- ``FrameMetricError``
- ``FrameDifferenceScanRequest``
- ``FrameDifferenceKind``
- ``FrameDifferenceSample``
- ``FrameDifferenceUpdate``
- ``FrameDifferenceSpan``
- ``FrameSequenceAnomaly``
- ``FrameDifferenceReport``
- ``BlackDuplicateScanRequest``
- ``DuplicateDetectionMode``
- ``BlackFrameSpan``
- ``DuplicateFrameRun``
- ``BlackDuplicateScanUpdate``
- ``BlackDuplicateScanReport``
- ``VisualScanResult``
- ``SceneCutMarker``
- ``FrameVisualSignature``
- ``ActiveAreaEstimate``
- ``ContactSheetRequest``
- ``ContactSheetFrameSelection``
- ``ContactSheetLayout``
- ``ContactSheetTileMetadata``
- ``ContactSheetResult``
- ``ContactSheetError``
- ``MediaIntegrityScanRequest``
- ``MediaIntegrityScanMode``
- ``MediaIntegrityIssueKind``
- ``MediaIntegritySeverity``
- ``MediaIntegrityIssue``
- ``MediaIntegrityStreamSummary``
- ``MediaIntegrityProgress``
- ``MediaIntegrityReport``
- ``HDRMetadataTimelineRequest``
- ``HDRFormatKind``
- ``HDRFrameSpan``
- ``HDRMetadataState``
- ``HDRMetadataChangeEvent``
- ``HDRMetadataTimelineSpan``
- ``DolbyVisionActiveAreaSpan``
- ``HDR10PlusTimelineSpan``
- ``DolbyVisionL1Sample``
- ``DolbyVisionL1Summary``
- ``HDRMetadataTimelineUpdate``
- ``HDRMetadataTimelineReport``

### Subtitles and live ASS

- <doc:SubtitlesAndLiveASS>
- ``LiveASSSlot``
- ``FontSource``
- ``SubtitleVisibility``
- ``RenderedSubtitleRect``
- ``SubtitleRenderGeometry``
- ``SubtitleDynamicRangePolicy``
- ``SubtitleEngineDiagnostics``
- ``ASSYCbCrMatrixHeader``
- ``SubtitleError``
- ``ASSBatchInspectionRequest``
- ``ASSScriptSource``
- ``ASSFontSource``
- ``ASSSampleTimes``
- ``ASSInspectionSample``
- ``ASSInspectedEvent``
- ``ASSAttributionConfidence``
- ``ASSCanvasEdge``
- ``ASSFontDiagnostic``
- ``ASSGlyphDiagnosticConfidence``
- ``ASSBatchInspectionReport``
- ``ASSInspectionError``
- ``ASSBitmapPixelFormat``
- ``ASSBitmapRasterizationRequest``
- ``ASSRasterizedBitmapFrame``
- ``SubtitleVisualDiffRequest``
- ``SubtitleVisualChangeKind``
- ``SubtitleVisualDiffSample``
- ``SubtitleVisualDiffReport``
- ``BitmapSubtitleExtractionRequest``
- ``BitmapSubtitleCue``
- ``BitmapSubtitleObject``
- ``BitmapSubtitleExtractionResult``
- ``DVDCLUTProvenance``
- ``BitmapSubtitleError``

### Timeline, PCM, and audio QC

- ``PlaybackRange``
- ``ExternalAudioSource``
- ``FrameStepAudioBurst``
- ``AudioWaveformPeaks``
- ``AudioPeakBucket``
- ``TimelineThumbnail``
- ``TimelineError``
- ``PCMExtractionRequest``
- ``PCMChannelLayoutMode``
- ``PCMSampleFormat``
- ``PCMSamples``
- ``PCMTimingProvenance``
- ``PCMBuffer``
- ``PCMChunk``
- ``AudioProbeBuffer``
- ``AudioQCConfiguration``
- ``AudioQCAccumulator``
- ``AudioInspection``
- ``AudioLoudness``
- ``AudioChannelInspection``
- ``AudioSilenceSpan``

### Telemetry

- ``ActivePipelineInfo``
- ``PlaybackDiagnostics``

### DVD and Blu-ray

- <doc:DVDAndBDMV>
- ``DVDCatalog``
- ``DVDTitleInfo``
- ``DVDChapterInfo``
- ``DVDTrackInfo``
- ``DVDVideoStandard``
- ``DVDCSSStatus``
- ``BDMVCatalog``
- ``BDMVPlaylistInfo``
- ``BDMVPlayItemInfo``
- ``BDMVChapterInfo``
- ``BDMVTrackInfo``
- ``BDMVSourceProvider``
- ``FolderBDMVSourceProvider``
- ``BDMVRemuxPlan``
- ``BDMVRemuxReport``
- ``BDMVRemuxStream``
- ``BDMVRemuxStreamStats``
- ``BDMVOmittedStream``
- ``BDMVOmittedStreamReason``
- ``BDMVRemuxTimeRange``
- ``BDMVRemuxChapter``
- ``BDMVTimestampCorrections``
- ``BDMVSharedPIDAudioStatus``
- ``BDMVDolbyVisionELStatus``

### Build and errors

- ``PsychoFrame/PsychoFrame``
- ``PsychoFrameBuildFlavor``
- ``PsychoFrameError``
