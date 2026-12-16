# ``PsychoFrame``

Chromeless video playback, subtitle rendering and frame inspection for macOS apps.

## Overview

Psycho Frame is an embeddable Swift package for macOS 27 and later on Apple Silicon. It demuxes and
decodes with FFmpeg and VideoToolbox, presents frames through `AVSampleBufferDisplayLayer`, and uses
`AVSampleBufferRenderSynchronizer` as the clock. It draws only video and subtitles: the host app owns
every control, menu and window.

A ``PsychoFrameController`` plays one source at a time and is shown by one ``PsychoFrameViewport``.
Each controller is isolated, with its own clock, renderer, `libass` instance and caches, and it writes
nothing to disk. System media controls, Picture-in-Picture and display sleep assertions stay off unless
the host opts in.

Inspection features are opt-in through ``PsychoFrameCapability`` in ``PsychoFrameConfiguration``. A
capability that is not enabled starts no task, timer, cache or extra decode pass.

## Topics

### Essentials

- <doc:HostIntegration>
- ``PsychoFrameController``
- ``PsychoFrameViewport``
- ``PsychoFrameConfiguration``
- ``PsychoFrameCapability``
- ``PlaybackClock``

### Sources and probing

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

### Decode and audio policies

- ``DecoderPolicy``
- ``DeinterlaceMode``
- ``AudioTimePitchPolicy``
- ``SlowMotionAudioPolicy``
- ``EmbeddedSubtitlePolicy``

### Picture geometry

- ``ViewportDisplayPolicy``
- ``CropMode``
- ``AspectMode``
- ``ScalingFilter``
- ``ViewportTransform``
- ``ViewportGeometry``
- ``VideoGeometry``
- ``VideoSize``

### Color and HDR output

- ``ColorOverride``
- ``ColorMetadata``
- ``YCbCrMatrixKind``
- ``HDROutputMode``
- ``HDROutputLayerPolicy``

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

### Frame inspection

- <doc:FrameInspectionAndMetal>
- ``TappedVideoFrame``
- ``FrameMetadata``
- ``GOPRingBufferStats``
- ``VideoPacketIndex``
- ``VideoPacketEntry``
- ``VideoPacketIndexer``
- ``KeyframeSearchDirection``
- ``RationalTime``
- ``Rational``

### Timeline and audio tools

- ``PlaybackRange``
- ``ExternalAudioSource``
- ``FrameStepAudioBurst``
- ``AudioWaveformPeaks``
- ``AudioPeakBucket``
- ``TimelineThumbnail``
- ``TimelineError``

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

### Build and errors

- ``PsychoFrame/PsychoFrame``
- ``PsychoFrameBuildFlavor``
- ``PsychoFrameError``
