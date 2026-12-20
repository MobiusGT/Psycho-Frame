# Subtitles and Live ASS

Show embedded subtitle tracks, hot-reload ASS scripts in memory, inspect batch renders, and diff script revisions.

## Overview

Each ``PsychoFrameController`` owns a private `libass` library and renderer. Embedded tracks (ASS and
SSA, SRT, WebVTT, MP4 `mov_text`, Blu-ray PGS, and DVD VobSub) and live scripts draw into an SDR overlay
above the video, sized to the fitted picture, so crop, aspect, zoom, and pan apply to both.

### Embedded tracks

``PsychoFrameConfiguration/embeddedSubtitlePolicy`` picks the track after open. It defaults to
``EmbeddedSubtitlePolicy/off`` so the host decides. Select a track by its stream index from
`MediaInfo.subtitleTracks`, or pass `nil` to select none:

```swift
if let track = controller.mediaInfo?.subtitleTracks.first {
    try await controller.selectSubtitleTrack(track.streamIndex)
}
await controller.setSubtitleVisibility(embedded: true, liveOverride: false)
```

### Live ASS slots

Enable ``PsychoFrameCapability/inMemoryLibassHotReload`` (alias ``PsychoFrameCapability/liveASSOverride``)
for two resident script slots. Replace only the slot that changed, then switch slots without reparsing:

```swift
try await controller.registerFonts([.fileURL(fontURL)])
try await controller.setLiveASSOverride(primaryScript, slot: .primary)
try await controller.setLiveASSOverride(revisedScript, slot: .secondary)
await controller.setActiveLiveASSSlot(.secondary)
```

Fonts attached to a Matroska file are read from its headers without scanning the clusters.
``PsychoFrameController/clearRegisteredFonts()`` removes fonts the host registered.

### Measure rendered subtitles

With ``PsychoFrameCapability/subtitleBoundingRects``, ``PsychoFrameController/renderedSubtitleRects``
lists every region on screen. Each ``RenderedSubtitleRect`` carries video pixel and normalized
coordinates; ``ViewportGeometry/viewRect(for:in:)`` maps one into the viewport for safe-area and
collision overlays.

### Off-clock ASS batch inspection, transparent RGBA rasterization, and visual diff

Enable ``PsychoFrameCapability/assBatchInspection`` to run isolated off-clock `libass` analysis and
rasterization without a live playback controller or video decoder:

- ``PsychoFrameTools/inspectASS(_:)`` and ``PsychoFrameTools/inspectASSBatch(_:)`` accept an
  ``ASSBatchInspectionRequest`` (script text or file, private ``ASSFontSource`` fonts, explicit or
  script-derived ``ASSSampleTimes``, optional `allowSystemFontFallback`, and optional video
  compositing). Each ``ASSInspectionSample`` reports per-event isolated bounds, composed bounds,
  visible contribution after occlusion, ``ASSCanvasEdge`` clipping, three-tier
  ``ASSAttributionConfidence``, and ``ASSFontDiagnostic`` entries.
- ``PsychoFrameTools/rasterizeASSBitmaps(_:)`` accepts an ``ASSBitmapRasterizationRequest`` and streams
  ``ASSRasterizedBitmapFrame`` bitmaps composited in `Float32` premultiplied RGBA over a transparent
  canvas and quantized once to ``ASSBitmapPixelFormat/premultipliedRGBA8`` or
  ``ASSBitmapPixelFormat/straightRGBA8``. Use ``ASSSampleTimes/distinctEventSpans`` for static
  start/end epochs or ``ASSSampleTimes/distinctRenderedSpans(frameRate:)`` to step animated scripts on
  an exact rational frame grid inside active event intervals while collapsing silent gaps and
  trailing clear-screen epochs into empty frames. Set `allowSystemFontFallback` to `false` on either
  ``ASSBitmapRasterizationRequest`` or ``ASSBatchInspectionRequest`` to restrict `libass` strictly to
  attached private fonts.
- ``PsychoFrameTools/diffASSVisuals(_:)`` and ``PsychoFrameTools/compareASSVisuals(_:)`` compare
  baseline and candidate scripts on a shared renderer using ``SubtitleVisualDiffRequest``, returning
  ``SubtitleVisualDiffSample`` pixel deltas, connected changed regions, ``SubtitleVisualChangeKind``
  classifications, layout vectors, and a streaming ``SubtitleVisualDiffReport``.

### HDR video

Subtitle layers always use `CALayer.DynamicRange.standard` with a contents headroom of 1.0, so
`#FFFFFF` text sits at SDR reference white (BT.2408, 203 nits) instead of peak HDR brightness.
``PsychoFrameConfiguration/subtitleReferenceWhiteNits`` below 203 dims subtitles over HDR video shown
with EDR headroom. When ``PsychoFrameController/hdrOutputEnabled`` is `false`, the video is tone-mapped
to SDR and subtitles stay at full SDR white. ``PsychoFrameController/subtitleDynamicRangePolicy``
reports the policy in effect.

### Diagnostics

``PsychoFrameController/subtitleDiagnostics()`` returns ``SubtitleEngineDiagnostics``: missing glyphs,
selected and fallback fonts, parse counts, and the script's ``ASSYCbCrMatrixHeader``. Compare the header
with ``ColorMetadata/expectedASSYCbCrMatrixHeader(width:height:)`` to catch matrix mismatches.
