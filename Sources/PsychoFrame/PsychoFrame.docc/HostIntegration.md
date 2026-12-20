# Host Integration

Add the package, mount a viewport, configure opt-in capabilities, and drive playback from your own controls.

## Overview

A host app creates one ``PsychoFrameController`` per document or player surface, shows it in one
``PsychoFrameViewport``, and calls the controller from its own buttons, menus, and shortcuts. Psycho
Frame never adds chrome, registers Now Playing metadata, takes media keys, or enables
Picture-in-Picture unless the configuration asks for it.

### Add the package

Psycho Frame needs Swift 6.4 or later in Swift 6 mode on macOS 27 or later (Apple Silicon). Add the
dependency and the `PsychoFrame` product to the host target:

```swift
// Package dependencies
.package(url: "https://github.com/MobiusGT/Psycho-Frame.git", from: "0.4.1")

// Target dependencies
.product(name: "PsychoFrame", package: "Psycho-Frame")
```

### Mount a viewport

The viewport is a SwiftUI view. It reports the fitted video rectangle, including zoom and pan, in
local points with a top-left origin.

```swift
import PsychoFrame
import SwiftUI

struct PlayerView: View {
    let url: URL
    @State private var controller = PsychoFrameController(configuration: .default)

    var body: some View {
        PsychoFrameViewport(controller: controller) { rect in
            // Position overlays over the picture.
        }
        .task(id: url) {
            try? await controller.open(.file(url))
        }
        .onDisappear {
            Task { await controller.teardown() }
        }
    }
}
```

``PsychoFrameController/close()`` closes the media and keeps the viewport mounted for the next
``PsychoFrameController/open(_:)``. ``PsychoFrameController/teardown()`` also unmounts the surface; call
it when the window or document closes.

### Read the clock in a leaf view

``PlaybackClock`` is read on demand from the synchronizer, so it never invalidates views that observe
the controller. Put timecode and scrubber views in small leaf views that pull from
``PlaybackClock/times(every:)`` inside a `task`. Never read the clock in a parent body, or the parent
and the viewport redraw on every tick.

### Opt into features and inspect capability status

``PsychoFrameConfiguration/enabledCapabilities`` starts empty. Add only what the host uses:

```swift
let controller = PsychoFrameController(configuration: PsychoFrameConfiguration(
    enabledCapabilities: [.packetIndex, .gopRingBuffer, .frameTap, .pipelineTelemetry],
    viewportDisplayPolicy: .init(cropMode: .mkvPixelCrop, aspectMode: .displayDAR)))
```

``PsychoFrameConfiguration/isEnabled(_:)`` also checks the build flavor, so a `VIDEO_TS` request is
ignored in the LGPL build. Calls that need a missing capability fail immediately with typed errors
(such as ``TimelineError/disabled(_:)``, ``AlignmentError/capabilityDisabled(_:)``,
``StillImageError/capabilityDisabled(_:)``, or ``ASSInspectionError/capabilityDisabled(_:)``) before
allocating decoders, `libass` sessions, or Metal pipelines.

Use ``CapabilityReport`` to surface compiled, machine, source, and host-configuration availability in
host diagnostics without probing hardware or allocating resources. When running multiple concurrent
inspection tasks or dual Metal taps, pass a ``ResourceBudgetConfiguration`` in
``PsychoFrameConfiguration/resourceBudget`` or share a ``ResourceBudgetCoordinator`` to cap CPU and
GPU memory pressure.

### Importing `Foundation` alongside `PsychoFrame`

`Foundation` defines its own `AlignmentOptions` option set on macOS, and the ``PsychoFrame/PsychoFrame``
namespace enum shadows module-qualified lookups. When a host file imports both `Foundation` and
`PsychoFrame`, use ``TimelineAlignmentOptions`` (a direct type alias for ``AlignmentOptions``) when
configuring ``PsychoFrameTools/solveAlignment(leader:follower:options:progress:)`` or
``PsychoFrameTools/resolveAlignmentSpan(leader:follower:leaderRange:anchors:options:)``.

### Network share I/O notes

``PsychoFrameTools/inspectBDMVPlaylistRemux(from:playlistID:angle:chapterRange:)`` demuxes and reads
the selected packet range across the playlist's `.m2ts` clips to compute exact repacked payload sizes
(including LPCM rewrapping and merged PGS display sets) and keyframe lead-in. On large Blu-ray
playlists mounted over SMB or other network shares, pre-flight inspection carries the same sequential
read I/O cost as scanning the selected range. Always run it in a cancellable task so cancelling the
task immediately aborts blocking reads.

### Control HDR output

HDR10 (PQ) and HLG video uses the display's EDR headroom by default. Set
``PsychoFrameController/hdrOutputEnabled`` to `false` to tone-map it into SDR instead. The change
applies at once while playing or paused and persists across opens. SDR video looks the same either
way, and ``ColorOverride`` decides whether a stream counts as HDR.

```swift
controller.hdrOutputEnabled = false
switch controller.hdrOutputMode {
case .standardDynamicRange: break        // SDR video: nothing to change
case .toneMappedToSDR: break             // HDR video shown in SDR
case .extendedDynamicRange: break        // HDR video with EDR headroom
}
```

The controller applies ``HDROutputLayerPolicy`` to its display layer: `CALayer.DynamicRange.high`
when on, and `.standard` with `toneMapMode = .ifSupported` when off. Decoding and pixel buffers are
untouched, so hardware decode, ``DecoderPolicy/forceSoftwareRaw``, and color overrides behave the same.
Subtitles stay anchored to SDR reference white in both modes. Off-clock captures, video scopes, the
frame tap, and PNG exports keep their own color handling.

### Keep embedded players quiet

``PsychoFrameConfiguration`` defaults keep system integration off:
``PsychoFrameConfiguration/integratesWithSystemMediaControls`` and
``PsychoFrameConfiguration/allowsPictureInPicture`` are `false`, and deinterlacing is off. Set
``PsychoFrameConfiguration/audioOutputEnabled`` to `false` for headless tests and silent previews.
