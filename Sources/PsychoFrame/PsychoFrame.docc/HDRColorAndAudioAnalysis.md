# HDR Color, Stills, and Audio Analysis

Decode and export HDR PNG stills, sample display-referred luminance, extract exact-timestamp PCM, and run EBU R128 loudness QC.

## Overview

Psycho Frame's color and audio tools operate on exact source signals with explicit provenance so host
applications can verify mastering metadata, loudness targets, and pixel values without hidden display
conversions.

### Display-referred HDR color sampling

Call ``PsychoFrameController/sampleCurrentFrameColor(at:options:)`` for the active playback picture, or
``PsychoFrameTools/sampleFrameColor(source:at:normalizedPoint:options:)`` and
``PsychoFrameTools/sampleFrameColor(in:at:options:)-(SoftwareVideoFrame,_,_)`` off the clock. Each
``SampledFrameColor`` reports native YCbCr values, range-expanded RGB, linear display luminance in nits
(applying SMPTE ST 2084 PQ or ``HLGDisplayAssumptions`` for HLG), BT.2390 SDR reference sRGB
(``SDRReferenceSRGB``), and full ``ColorMetadataProvenance``.

### Bounded still decoding and PNG Third Edition export

``PsychoFrameTools/decodeStillImage(from:options:)-(URL,_)`` and
``PsychoFrameTools/decodeStillImage(from:options:)-(Data,_)`` decode PNG, JPEG, HEIF, and AVIF stills
under strict dimension, pixel-count, and byte caps (``StillImageDecodeOptions``). Each
``DecodedStillImage`` preserves PNG Third Edition `cICP`, `mDCV`, and `cLLI` chunks, ICC profiles
(``ICCProfileInfo``), EXIF ``ImageOrientation``, ``AlphaMode``, and auxiliary HDR gain maps
(``HDRGainMapInfo``) alongside independent access to the base image.

Enable ``PsychoFrameCapability/hdrStillExport`` to encode standards-compliant PNG Third Edition files
via ``PsychoFrameTools/encodeStillPNG(_:options:)-(SoftwareVideoFrame,_)`` and
``PsychoFrameTools/exportStillPNG(_:to:options:)-(SoftwareVideoFrame,_,_)``:

- ``HDRStillExportMode/hdrPQ16Bit`` and ``HDRStillExportMode/hdrHLG16Bit`` write 16-bit full-range
  BT.2020 PNGs with `cICP`, `mDCV`, and policy-driven `cLLI` chunks (``PNGContentLightLevelPolicy``).
- ``HDRStillExportMode/sdrToneMapped(targetPeakNits:bitDepth:)`` applies BT.2390 reference tone mapping
  to 8-bit or 16-bit sRGB PNGs.

### Exact-timestamp PCM extraction

``PsychoFrameTools/extractPCM(_:)`` and ``PsychoFrameTools/streamPCM(_:)`` decode audio off the clock
on the same timestamp clock as ``PsychoFrameTools/extractWaveformPeaks(from:trackIndex:bucketCount:)``.
Encoder priming and Opus pre-skip are trimmed once during decode and recorded in
``PCMTimingProvenance`` along with any resampler latency, negative-PTS trimming, gaps, or overlaps.
Use ``PsychoFrameTools/extractAudioProbe(source:at:duration:sampleRate:trackIndex:)`` to extract short
mono correlation windows.

### EBU R128 and ITU-R BS.1770-5 audio QC

``PsychoFrameTools/inspectAudio(_:configuration:)-(PCMExtractionRequest,_)`` and
``PsychoFrameTools/inspectAudio(_:configuration:)-(PCMBuffer,_)`` compute integrated, momentary, and
short-term loudness, loudness range (LRA), 4x oversampled true peak (dBTP), sample peak, DC offset,
clipped sample runs, and ``AudioSilenceSpan`` intervals into an ``AudioInspection``. Feed streaming
chunks incrementally with ``AudioQCAccumulator`` to keep memory constant on long tracks.
