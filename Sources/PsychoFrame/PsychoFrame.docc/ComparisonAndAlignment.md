# Comparison, Alignment, and Scanners

Synchronize two sources, solve frame and drift alignment automatically, measure PSNR and SSIM, and scan for anomalies.

## Overview

Psycho Frame supports both live side-by-side playback comparison and headless off-clock quality-control
pipelines for verifying encodes, transfers, and edits across sources.

### Live synchronized playback comparison

Enable ``PsychoFrameCapability/clockSync`` on the leader ``PsychoFrameController`` to drive one or more
followers through ``PsychoFrameController/attachFollower(_:offset:unequalFrameRatePolicy:allowMixedDecodePaths:)``.
Supply a ``ComparisonOffset`` (exact frame offset, time offset, or piecewise ``TimelineAlignment``) and
update it live with ``PsychoFrameController/updateComparisonOffset(_:)``.

For atomic frame-accurate reference stepping across both sources, enable
``PsychoFrameCapability/packetIndex``, ``PsychoFrameCapability/gopRingBuffer``, and
``PsychoFrameCapability/dualSourceMetalTap``, register
``PsychoFrameController/setReferenceComparisonHandler(_:)``, and step or seek both decoders together via
``PsychoFrameController/stepBoth(delta:)`` and
``PsychoFrameController/seekBoth(to:exact:matchPolicy:)-(CMTime,_,_)``. Each synchronized step returns a
``ComparisonSyncToken`` and delivers a ``ReferenceComparisonResult`` paired by
``ReferenceComparisonPairer``.

### Automated timeline alignment

Enable ``PsychoFrameCapability/autoAlignment`` and call
``PsychoFrameTools/solveAlignment(leader:follower:options:progress:)`` to find constant offsets, speed
drift ratios, and mid-file cuts using FFT audio cross-correlation and DCT luma visual snapping:

```swift
let config = PsychoFrameConfiguration(enabledCapabilities: [.autoAlignment])
let options = TimelineAlignmentOptions(configuration: config)
let alignment = try await PsychoFrameTools.solveAlignment(
    leader: .file(sourceA),
    follower: .file(sourceB),
    options: options
)
```

Because `Foundation` declares its own `AlignmentOptions` type and the ``PsychoFrame/PsychoFrame``
namespace enum shadows module qualification, prefer ``TimelineAlignmentOptions`` in files that import
both `Foundation` and `PsychoFrame`. Use
``PsychoFrameTools/resolveAlignmentSpan(leader:follower:leaderRange:anchors:options:)`` with manual
``AlignmentAnchor`` locks to refine a subrange without re-solving the entire file.

### Frame metrics and difference scanning

Measure two decoded frames directly with ``PsychoFrameTools/computePSNR(_:_:domain:regionOfInterest:)``,
``PsychoFrameTools/computeSSIM(_:_:domain:regionOfInterest:)``, and
``PsychoFrameTools/compareFrames(_:_:domain:regionOfInterest:)`` (returning
``FrameMetricResult`` with per-plane ``FramePlaneMetrics`` and subsampling-aware ``RegionOfInterest``
cropping).

To scan entire aligned timelines off the clock, use ``PsychoFrameTools/streamFrameDifferences(_:)``,
``PsychoFrameTools/scanFrameDifferences(_:)``, ``PsychoFrameTools/findFirstDifference(_:)``, and
``PsychoFrameTools/findNextDifference(_:after:)`` with a ``FrameDifferenceScanRequest``.

### Automated QC scanners and contact sheets

Psycho Frame provides pull-based, cancellable scanners that never retain unbounded frame history:

- **Black frames and duplicates:** ``PsychoFrameTools/streamBlackAndDuplicateScan(_:)`` and
  ``PsychoFrameTools/scanBlackAndDuplicateFrames(_:)`` detect range-aware black spans
  (``BlackFrameSpan``) and exact or reference-relative near-duplicate runs (``DuplicateFrameRun``).
- **Scene cuts and active area:** ``VisualScanResult``, ``SceneCutMarker``, ``FrameVisualSignature``,
  and ``ActiveAreaEstimate`` classify cuts and letterbox or pillarbox crop areas in a single pass.
- **Container and decode integrity:** ``PsychoFrameTools/streamMediaIntegrity(_:)`` and
  ``PsychoFrameTools/scanMediaIntegrity(_:)`` audit packet monotonicity, timestamp gaps, and optional
  decode errors into a ``MediaIntegrityReport``.
- **HDR dynamic metadata timeline:** ``PsychoFrameTools/streamHDRMetadataTimeline(_:)`` and
  ``PsychoFrameTools/scanHDRMetadataTimeline(_:)`` track static color transitions, Dolby Vision Level 1
  and Level 5 spans, and HDR10+ scene windows into an ``HDRMetadataTimelineReport``.
- **Contact sheets:** ``PsychoFrameTools/generateContactSheet(_:)`` and
  ``PsychoFrameTools/exportContactSheet(_:to:)`` composite indexed tiles with SMPTE ``Timecode`` labels
  into a bounded PNG sheet with ``ContactSheetTileMetadata``.
