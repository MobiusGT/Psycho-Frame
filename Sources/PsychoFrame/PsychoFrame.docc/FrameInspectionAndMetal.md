# Frame Inspection and Metal

Step through cached frames, read native YCbCr planes without copies, run off-clock transforms, and compute Metal video scopes.

## Overview

Inspection features are opt-in. ``PsychoFrameCapability/gopRingBuffer`` keeps a memory-capped ring of
decoded frames around the paused playhead, and ``PsychoFrameCapability/zeroCopyYCbCrFrameTap`` (alias
``PsychoFrameCapability/frameTap``) returns those frames as ``TappedVideoFrame`` values. Playing evicts
the ring, so normal playback holds no extra frames.

### Step and snapshot

```swift
await controller.pause()
if let frame = try await controller.stepFrame(by: 1) {
    print(frame.pts.milliseconds, frame.metadata.pictureType ?? "?")
}
let strip = await controller.bufferedFrames(radius: 2)
let current = await controller.currentFrameSnapshot()
```

Steps inside the cached group of pictures hit memory without re-decoding. ``GOPRingBufferStats`` from
``PsychoFrameController/gopRingBufferStats`` shows how much the ring holds against its limits.

### Raw fields and native samples

``DecoderPolicy/forceSoftwareRaw`` decodes with libavcodec, keeps interlaced fields woven as coded, and
delivers native YCbCr samples. It also forces ``DeinterlaceMode/off``. Read the cadence from
``FrameMetadata/repeatPict``, ``FrameMetadata/fieldOrder``, and ``FrameMetadata/pictureType``.

For smooth hardware playback paired with software-accurate inspection while paused, select
``DecoderPolicy/hardwarePlayRawPause`` alongside ``PsychoFrameCapability/dualSourceMetalTap``. The
controller streams VideoToolbox frames during playback and refines stopped presentations with a native
software decode delivered to ``PsychoFrameController/setMetalFrameTap(_:)``.

### Bind planes to Metal

``TappedVideoFrame/pixelBuffer`` is the decoder's IOSurface-backed buffer. When using
``PsychoFrameController/setMetalFrameTap(_:)``, Psycho Frame delivers ``TappedMetalFrame`` values whose
native luma and chroma `MTLTexture` planes are already bound with full ``FrameIdentity``,
``ColorMetadataProvenance``, and ``ProcessingProvenance`` metadata.

If you bind ``TappedVideoFrame/pixelBuffer`` yourself, create one `CVMetalTextureCache` per device and
wrap each plane:

```swift
func bindNV12(_ frame: TappedVideoFrame, cache: CVMetalTextureCache,
              encoder: any MTLRenderCommandEncoder) -> [CVMetalTexture]? {
    frame.pixelBuffer.withUnsafeBuffer { buffer in
        var planes = [CVMetalTexture]()
        for (plane, format) in [MTLPixelFormat.r8Unorm, .rg8Unorm].enumerated() {
            var ref: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, buffer, nil, format, CVPixelBufferGetWidthOfPlane(buffer, plane),
                CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &ref)
            guard status == kCVReturnSuccess, let ref, let texture = CVMetalTextureGetTexture(ref) else { return nil }
            encoder.setFragmentTexture(texture, index: plane)
            planes.append(ref)
        }
        return planes
    }
}
```

Keep the returned wrappers alive until the GPU finishes. 10-bit buffers need `r16Unorm` and
`rg16Unorm`. When a CPU copy is fine, ``TappedVideoFrame/makeBGRA()`` and
``TappedVideoFrame/makeCGImage()`` convert lazily with ``TappedVideoFrame/effectiveColorMetadata``, and
``TappedVideoFrame/lumaChecksum()`` hashes the luma plane for regression tests.

### Off-clock frame extraction and source transforms

``FrameExtractor`` pulls exact ``SoftwareVideoFrame`` batches off the playback clock by frame ordinal,
presentation time, or SMPTE ``Timecode``, reusing a shared ``VideoPacketIndex`` and respecting
``AV1FilmGrainPolicy``. Pass an array of ``SourceTransform`` steps (rational retiming, `bwdif`
deinterlacing via ``BWDIFConfiguration``, split high-depth inverse telecine via ``IVTCConfiguration``,
or `libzimg` scaling and color conversion via ``ZScaleOutputOptions``) to inspect filtered output with
per-frame ``ProcessingProvenance`` and ``ContributingFrameReference`` traceability.

### Metal and software video scopes

Enable ``PsychoFrameCapability/videoScopes`` and reuse one ``VideoScopeEngine`` instance across polls
to compute any combination of ``VideoScopeKind`` outputs (pixel probe, false-color luminance heatmap,
luma waveform, RGB parade, Cb/Cr vectorscope with graticule targets, and histogram). Call
``PsychoFrameController/currentVideoScopes(request:using:)`` for live playback sampling or
``VideoScopeEngine/computeVideoScopes(for:request:)-(TappedMetalFrame,_)`` for native Metal textures.
``VideoScopeEngine`` reuses bounded shared GPU scratch buffers across polls and falls back to the
double-precision software sampler for ``SoftwareVideoFrame`` and ``HostPixelBufferInput``.

### Packet index and persistent cache

``PsychoFrameCapability/packetIndex`` builds a ``VideoPacketIndex`` in the background by demuxing
without decoding. It gives frame numbers, keyframe lookup with ``KeyframeSearchDirection``, and
variable frame rate detection. ``PsychoFrameController/waitForPacketIndex()`` waits for it,
``PsychoFrameTools/indexVideoPackets(_:)`` builds one without a controller, and ``PacketIndexCache``
with ``PsychoFrameTools/indexVideoPacketsCached(for:cache:options:)`` persists zlib-compressed,
SHA-256-verified indexes across sessions.

### Off-clock stills

``PsychoFrameCapability/offClockFrameCapture`` enables
``PsychoFrameController/captureFrame(atMs:includeSubtitles:)``, which decodes any frame through its own
reader without moving the clock. HDR frames are tone-mapped to sRGB.
