# ``PsychoFrame/PsychoFrameTools``

## Topics

### Probing and indexing

- ``probe(_:)``
- ``indexVideoPackets(_:)``
- ``indexVideoPacketsCached(for:cache:options:)``
- ``lumaChecksum(of:)-(CVPixelBuffer)``
- ``lumaChecksum(of:)-(CVReadOnlyPixelBuffer)``

### Off-clock captures and thumbnails

- ``captureFrame(from:at:displayPolicy:colorOverride:)``
- ``generateThumbnailStrip(from:count:maxDimension:)``
- ``extractLumaThumbnails(source:around:frameCount:size:)``
- ``generateContactSheet(_:)``
- ``exportContactSheet(_:to:)``

### Video scopes and HDR color sampling

- ``computeVideoScopes(for:request:configuration:)-(SoftwareVideoFrame,_,_)``
- ``computeVideoScopes(for:request:configuration:)-(HostPixelBufferInput,_,_)``
- ``computeVideoScopes(for:request:configuration:)-(TappedMetalFrame,_,_)``
- ``sampleFrameColor(in:at:options:)-(SoftwareVideoFrame,_,_)``
- ``sampleFrameColor(in:at:options:)-(HostPixelBufferInput,_,_)``
- ``sampleFrameColor(source:at:normalizedPoint:options:)``

### Still image decoding and PNG export

- ``decodeStillImage(from:options:)-(URL,_)``
- ``decodeStillImage(from:options:)-(Data,_)``
- ``encodeStillPNG(_:options:)-(HostPixelBufferInput,_)``
- ``encodeStillPNG(_:options:)-(SoftwareVideoFrame,_)``
- ``exportStillPNG(_:to:options:)-(HostPixelBufferInput,_,_)``
- ``exportStillPNG(_:to:options:)-(SoftwareVideoFrame,_,_)``

### Timeline alignment and frame metrics

- ``solveAlignment(leader:follower:options:progress:)``
- ``resolveAlignmentSpan(leader:follower:leaderRange:anchors:options:)``
- ``computePSNR(_:_:domain:regionOfInterest:)``
- ``computePSNR(_:_:domain:)``
- ``computeSSIM(_:_:domain:regionOfInterest:)``
- ``computeSSIM(_:_:domain:)``
- ``compareFrames(_:_:domain:regionOfInterest:)``
- ``compareFrames(_:_:domain:)``

### Automated video and metadata scanners

- ``streamFrameDifferences(_:)``
- ``scanFrameDifferences(_:)``
- ``findFirstDifference(_:)``
- ``findNextDifference(_:after:)``
- ``streamBlackAndDuplicateScan(_:)``
- ``scanBlackAndDuplicateFrames(_:)``
- ``streamMediaIntegrity(_:)``
- ``scanMediaIntegrity(_:)``
- ``streamHDRMetadataTimeline(_:)``
- ``scanHDRMetadataTimeline(_:)``

### Audio PCM extraction and QC

- ``extractWaveformPeaks(from:trackIndex:bucketCount:)``
- ``extractPCM(_:)``
- ``streamPCM(_:)``
- ``extractAudioProbe(source:at:duration:sampleRate:trackIndex:)``
- ``inspectAudio(_:configuration:)-(PCMBuffer,_)``
- ``inspectAudio(_:configuration:)-(PCMExtractionRequest,_)``

### Subtitles and bitmap extraction

- ``inspectASS(_:)``
- ``inspectASSBatch(_:)``
- ``rasterizeASSBitmaps(_:)``
- ``diffASSVisuals(_:)``
- ``compareASSVisuals(_:)``
- ``extractBitmapSubtitles(_:)``
- ``extractAllBitmapSubtitles(_:)``

### DVD, Blu-ray, and lossless exports

- ``probeDVDCSSLibrary(at:)``
- ``catalogDVD(at:dvdCSSLibraryPath:)``
- ``catalogBDMV(at:)``
- ``inspectBDMVPlaylistRemux(from:playlistID:angle:chapterRange:)``
- ``exportBDMVPlaylistLossless(from:playlistID:angle:chapterRange:to:progress:)``
- ``exportBDMVPlaylistLosslessWithReport(from:playlistID:angle:chapterRange:to:progress:)``
- ``exportDVDTitleLossless(from:titleIndex:angle:chapterRange:to:dvdCSSLibraryPath:progress:)``
- ``exportLosslessClip(from:range:to:progress:)``
