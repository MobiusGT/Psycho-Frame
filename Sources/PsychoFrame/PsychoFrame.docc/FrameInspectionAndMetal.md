# Frame Inspection and Metal

Step through cached frames, read native YCbCr planes without copies, and index packets without decoding.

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

Steps inside the cached group of pictures land in a few milliseconds. ``GOPRingBufferStats`` from
``PsychoFrameController/gopRingBufferStats`` shows how much the ring holds against its limits.

### Raw fields and native samples

``DecoderPolicy/forceSoftwareRaw`` decodes with libavcodec, keeps interlaced fields woven as coded, and
delivers native YCbCr samples. It also forces ``DeinterlaceMode/off``. Read the cadence from
``FrameMetadata/repeatPict``, ``FrameMetadata/fieldOrder`` and ``FrameMetadata/pictureType``.

### Bind planes to Metal

``TappedVideoFrame/pixelBuffer`` is the decoder's IOSurface-backed buffer. Create one
`CVMetalTextureCache` per device and wrap each plane:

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

### Packet index

``PsychoFrameCapability/packetIndex`` builds a ``VideoPacketIndex`` in the background by demuxing
without decoding. It gives frame numbers, keyframe lookup with ``KeyframeSearchDirection`` and
variable frame rate detection. ``PsychoFrameController/waitForPacketIndex()`` waits for it;
``PsychoFrameTools/indexVideoPackets(_:)`` builds one without a controller.

### Off-clock stills

``PsychoFrameCapability/offClockFrameCapture`` enables
``PsychoFrameController/captureFrame(atMs:includeSubtitles:)``, which decodes any frame through its own
reader without moving the clock. HDR frames are tone-mapped to sRGB.
