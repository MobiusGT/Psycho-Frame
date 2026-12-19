# Engine file map

[Root index](../FILE-MAP.md)

## Package (./)
- `Package.swift` - PsychoFrame, ReelCore and ReelEngine libraries and the local or release-pinned PsychoFrameDeps binary

## Sidecar discovery (Sources/ReelCore/)
- `ExternalSubtitles.swift` - Search folders, filename matching and device/inode deduplication

## C bridge (Sources/CReelDeps/include/)
- `CReelDeps.h` - Vendored C imports including libavfilter graph, buffer source and sink APIs, Dolby Vision and HDR10+ side data

## Playback engine (Sources/ReelEngine/)
- `PlaybackEngine.swift` - `PlaybackEngine` (synchronizer clock, seek, tracks), `EngineCounters`
- `PlaybackEngine+Embedded.swift`, `PlaybackEngine+TimelineAudio.swift` - Embedded seams for PsychoFrame, `ExternalAudioInput`
- `Demuxer.swift`, `PacketStore.swift`, `SeekExecutor.swift` - `Demuxer`, reader `MediaSource`, `InputFormatOptions`, `Packet`, seek landing
- `Demuxer+BDMV.swift` - `PlayItemTimeline`, `PlayItemSplicer` (Blu-ray PlayItem trim, rebase and seek), `readFrame(into:)`
- `FormatDescriptionBuilder.swift` - Video format descriptions, bitstream color and HDR header probes, decode fallback
- `VTVideoDecoder.swift`, `SoftwareVideoDecoder.swift`, `SoftwareVideoDecoder+Native.swift` - VideoToolbox and libavcodec decode, raw fields and native YCbCr
- `VideoOutput.swift`, `VideoOutput+Overrides.swift` - `VideoOutput`, `PresentationOrderer`, color and display override seams
- `AudioDecoder.swift`, `AudioOutput.swift`, `AudioResampler.swift` - Audio decode and the renderer (silent unless the host enables output)
- `SubtitleDecoder.swift`, `SubtitleRenderer.swift`, `SubtitleTrackStore.swift` - `SubtitleTextEvent`, libass rendering, `SubtitleFonts`
- `BitmapSubtitles.swift`, `SubtitleCompositor.swift` - PGS, VobSub and DVB timelines, `SubtitleBitmap` compositing
- `ExternalSubtitleLoader.swift` - `ExternalSubtitleLoader.load` for `.srt`/`.ass`/`.vtt` sidecars (harness drops)
- `Deinterlacer.swift`, `HDRToneMapper.swift`, `DolbyVisionProbe.swift` - `FieldOrder`, GPU deinterlace, HDR tone mapping, Dolby Vision
- `ClipExporter.swift`, `FrameGrabber.swift`, `Thumbnail*.swift` - Stream-copy export, off-clock frames, keyframe thumbnails
