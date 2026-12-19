# ``PsychoFrame/PsychoFrameController``

## Topics

### Creating a player

- ``init(configuration:)``
- ``init(configuration:resourceBudgetCoordinator:)``
- ``configuration``
- ``attach(displayLayer:)``
- ``attach(subtitleLayer:)``

### Opening and closing media

- ``open(_:)``
- ``load(_:)-(MediaSource)``
- ``load(_:)-(ResolvedMediaSelection)``
- ``load(_:dvdCatalog:)``
- ``load(_:bdmvCatalog:)``
- ``openVideoTSTitle(_:titleIndex:angle:)``
- ``openBDMVPlaylist(_:playlistID:angle:)``
- ``bdmvCatalog``
- ``swapSource(to:preservingTime:)``
- ``swapSource(to:preservingTime:offset:)``
- ``close()``
- ``teardown()``
- ``mediaInfo``
- ``durationSeconds``

### Transport

- ``playbackState``
- ``clock``
- ``play()``
- ``pause()``
- ``rate``
- ``setRate(_:)``
- ``volume``
- ``setVolume(_:)``
- ``isMuted``
- ``setMuted(_:)``

### Seeking and stepping

- ``seek(_:)``
- ``seek(to:exact:)``
- ``seek(bySeconds:exact:)``
- ``seekCoalesced(to:exact:)``
- ``seekToKeyframe(direction:)``
- ``stepFrame(by:)``
- ``currentFrameIndex``
- ``snapToNearestFrame(ms:)``
- ``packetIndex``
- ``waitForPacketIndex()``

### Picture and geometry

- ``viewportDisplayPolicy``
- ``viewportTransform``
- ``viewportGeometry``
- ``videoContentRect``
- ``videoContentRect(in:)``
- ``updateViewportContainerSize(_:)``
- ``viewPointToVideoPixel(_:containerSize:)``
- ``videoPixelToViewPoint(_:containerSize:)``
- ``viewPointToPlayRes(_:containerSize:playRes:)``
- ``syncDisplayOverrides(reapplyPausedFrame:)``

### Color, HDR, and deinterlacing

- ``colorOverride``
- ``hdrOutputEnabled``
- ``hdrOutputMode``
- ``deinterlaceMode``
- ``setDeinterlaceMode(_:)``
- ``sourceFieldOrder``
- ``isSourceInterlaced``
- ``sampleCurrentFrameColor(at:options:)``
- ``currentVideoScopes(request:using:)``

### Tracks and subtitles

- ``tracks``
- ``selectAudioTrack(_:)``
- ``selectSubtitleTrack(_:)``
- ``selectedSubtitleTrackID``
- ``setSubtitleVisibility(embedded:liveOverride:)``
- ``embeddedSubtitlesVisible``
- ``liveASSOverrideVisible``
- ``setLiveASSOverride(_:slot:)``
- ``setActiveLiveASSSlot(_:)``
- ``activeLiveASSSlot``
- ``registerFonts(_:)``
- ``clearRegisteredFonts()``
- ``renderedSubtitleRects``
- ``subtitleDynamicRangePolicy``
- ``currentSubtitleBitmap()``
- ``currentSubtitleOverlayImage()``
- ``subtitleDiagnostics()``

### Frame inspection and Metal

- ``currentFrameSnapshot()``
- ``bufferedFrames(around:radius:)``
- ``gopRingBufferStats``
- ``setMetalFrameTap(_:)``
- ``captureFrame(atMs:includeSubtitles:)``
- ``captureFrame(at:includeSubtitles:)``
- ``generateThumbnailStrip(count:maxDimension:)``

### Timeline and audio tools

- ``playRange(_:preRoll:loop:onComplete:)``
- ``cancelActiveRange()``
- ``attachExternalAudio(_:)``
- ``externalAudioSource``
- ``audioPeaks``
- ``setFrameStepAudioBurstHandler(_:)``

### Comparison

- ``attachFollower(_:)``
- ``attachFollower(_:offset:unequalFrameRatePolicy:allowMixedDecodePaths:)``
- ``updateComparisonOffset(_:)``
- ``detachFollower(_:)``
- ``setReferenceComparisonHandler(_:)``
- ``stepBoth(delta:)``
- ``seekBoth(to:exact:matchPolicy:)-(CMTime,_,_)``
- ``seekBoth(to:exact:matchPolicy:)-(RationalTime,_,_)``

### Telemetry

- ``latestFrameMetadata``
- ``setFrameMetadataHandler(_:)``
- ``activePipelineInfo``
- ``diagnostics``
