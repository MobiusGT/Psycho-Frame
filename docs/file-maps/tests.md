# Tests file map

[Root index](../FILE-MAP.md)

## Feature tests (Tests/PsychoFrameTests/)
- `MediaOpenTests.swift` - Sidecar file and folder identities, playback header parsing, packet preservation and color metadata
- `SyntheticDVDFixture.swift`, `SyntheticBDMVFixture.swift` - Fixtures shared with the harness. This directory contains Swift Testing suites per feature
- `DepsFilterCapabilitiesTests.swift` - Flavor-specific filter lookup, PGS/DVD and SUP, zscale RGB and 10-bit fieldmatch graphs
- `SourceTransformTests.swift`, `FrameExtractorTests.swift` - Synthetic H.264 I_PCM clips, rational timing, 10-bit IVTC, batch work, zscale and visual references
- `FilterPipelineColorAccuracyTests.swift` - Planar RGB/RGBA channel-order canonicalization (`gbrp*`, `gbrap*`), resized cropped/uncropped `zscale` geometry across sampler/exporter/scopes/metrics, and single-expansion limited-range YCbCr-to-RGB color accuracy
- `DualMetalTapTests.swift`, `HybridDecodeTests.swift` - Metal plane layout, capability gate, raw refinement and supersession
- `ComparisonSyncTests.swift`, `FrameMetricsTests.swift` - Offset mapping, stale pair rejection, indexed dual transport and analytical metrics
- `AlignmentSolverTests.swift` - Swift AVC/PCM movies, luma windows, FFT shift and drift, held cels, edits, fallback and manual spans
- `TimecodeTests.swift`, `PacketIndexExtensionTests.swift` - Exact timecode labels, offsets and demux timestamp fallbacks
- `PacketIndexCacheTests.swift` - Shared AVC movie, exact disk round trips, invalidation, recovery and byte-limited eviction
- `MediaIntegrityTests.swift` - Packet anomaly and duration references, real demux and decode passes, progress and cancellation
- `HDRTimelineTests.swift` - Color, active area, luminance and scene references, inclusive sampling and cancellation
- `FrameDiffScannerTests.swift` - Analytical ROI, pair statistics, timeline navigation and shared Swift I_PCM MP4 fixture
- `ContactSheetTests.swift` - PNG dimensions, tile colors, stamps, selection order, allocation limits and cancellation
- `BlackDuplicateTests.swift` - Luma ranges and precision, active areas, padding and chroma sensitivity, near-match drift, synthetic MP4 and cancellation
- `ColorAndDolbyVisionTests.swift`, `SoftwareFrameAndIdentityTests.swift` - Synthetic HDR side data, still inputs, provenance, planes, capability gates and shared eviction
- `StillDecodingTests.swift` - ImageIO PNG, ICC, HEIF, AVIF, HDR gain-map auxiliary data, orientation, alpha and malformed image checks
- `HDRStillExportTests.swift` - Independent PNG chunk, CRC, depth, HDR metadata and quantization checks
- `VideoScopesTests.swift` - Capability gate, flat fields, primaries, crop, HDR reference signals, 10-bit PQ Metal parity, scratch buffer reuse/shrink, container provenance and frame lifetime
- `HDRColorSamplerTests.swift` - PQ, HLG, BT.2390, region and geometry references, synthetic MP4 and controller sampling
- `PCMExtractionTests.swift` - PCM fixtures, compressed AAC/Opus single-trim priming, sample alignment, resampling, stream parity and cancellation
- `AudioQCTests.swift` - Analytical loudness, gating, true peak, layout and channel diagnostics
- `ASSBatchInspectionTests.swift` - ASS fixtures, private font evidence, collision, occlusion, clipping, cancellation and synthetic MP4 compositing
- `ASSBitmapRasterizationTests.swift` - Transparent ASS RGBA rasterization, Float32 premultiplied/straight precision, active region clustering, rational frame-grid spans, `allowSystemFontFallback: false`, and validation/cancellation guards
- `SubtitleVisualDiffTests.swift` - Exact rectangle and color references, translation, event transitions and diff cancellation
- `BDMVRemuxReportTests.swift` - Read-only plans, stream routing, packet totals, keyframe lead-in and contiguous chapter parity
- `BitmapSubtitleExtractionTests.swift` - Binary SUP and DVD SPU fixtures, forced flags, clear times, palette provenance, limits and cancellation
- `ReleaseCompatibilityTests.swift` - External-host (`import PsychoFrame` without `@testable`) v0.2.0 API signature locks, `TimelineAlignmentOptions` collision guard, disabled-capability zero-overhead gates and `CapabilityReport` states

## Upstream tests (Tests/)
- `ReelCoreTests/`, `ReelEngineTests/` - Upstream suites. Run `ReelEngineTests` only for engine changes
- `ReelTests/`, `ReelUITests/` - Upstream app tests, outside the manifest
