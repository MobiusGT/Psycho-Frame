import CoreMedia
import CoreVideo
import CReelDeps
import ReelCore

/// Package-only sink. The presenter calls this in sample order, before the next frame.
/// No pixel buffers or pointers need to escape the callback.
package protocol VideoObservation: Sendable {
    var includesFrameDetails: Bool { get }
    var includesPipelineDiagnostics: Bool { get }
    func started(_ decoder: any VideoDecoding, parameters: CodecParameters, format: VideoFormat)
    func presented(_ frame: DecodedFrame)
    func dropped()
}

extension VideoObservation {
    package var includesPipelineDiagnostics: Bool { false }
}

extension PlaybackEngine {
    package func setVideoObservation(_ observer: (any VideoObservation)?) {
        videoObservation = observer
    }

    var softwareOptions: SoftwareVideoDecoder.Options {
        let threshold = configuration.ringBufferMaxFrames > 0
            ? max(SoftwareVideoDecoder.poolAllocationThreshold, configuration.ringBufferMaxFrames + 12)
            : SoftwareVideoDecoder.poolAllocationThreshold
        return .init(
            raw: configuration.rawVideo,
            inspect: videoObservation?.includesFrameDetails == true,
            poolAllocationThreshold: threshold,
            measureTiming: videoObservation?.includesPipelineDiagnostics == true
        )
    }

    package func setDeinterlaceEnabled(_ enabled: Bool) {
        shared.deinterlaceEnabled.store(enabled, ordering: .releasing)
    }

    package var isDeinterlaceEnabled: Bool {
        shared.deinterlaceEnabled.load(ordering: .acquiring)
    }

    package func setDisplayOverrides(_ overrides: VideoOutput.DisplayOverrides?) async {
        let normalized = overrides?.isIdentity == true ? nil : overrides
        shared.displayOverrides.withLock { $0 = normalized }
        if let output = shared.videoOutput.withLock({ $0 }) {
            await output.setDisplayOverrides(normalized)
        }
    }

    package var videoFieldOrder: FieldOrder {
        session?.video?.format.fieldOrder ?? .progressive
    }

    package var videoFormat: VideoFormat? {
        session?.video?.format
    }

    package var videoParameters: CodecParameters? {
        session?.demuxer.videoParameters
    }

    package var videoDemuxer: Demuxer? {
        session?.demuxer
    }

    package var audioVolume: Double {
        volume
    }

    package var isAudioMuted: Bool {
        muted
    }

    package var hasActiveAudioSession: Bool {
        session?.audio != nil
    }

    package var videoPixelCropInsets: (top: Int, bottom: Int, left: Int, right: Int) {
        guard let par = session?.demuxer.videoParameters?.pointer.pointee,
              let side = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_FRAME_CROPPING),
              side.pointee.size >= 16,
              let bytes = side.pointee.data else {
            return (0, 0, 0, 0)
        }
        func inset(_ offset: Int) -> Int {
            Int(UInt32(littleEndian: UnsafeRawPointer(bytes).loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        }
        return (inset(0), inset(4), inset(8), inset(12))
    }

    package func currentShownFrame() -> DecodedFrame? {
        shared.frameShown(at: currentTime) ?? shared.lastLandedFrame.withLock { $0 }
    }

    /// Presents an already-decoded frame from the GOP ring buffer without touching the demuxer or
    /// video decoder, updating the synchronizer clock and renderer in <1 ms.
    @discardableResult
    package func presentCachedFrame(_ frame: DecodedFrame) async -> PlaybackState? {
        guard session != nil, state.hasMedia else { return nil }
        if state == .playing {
            synchronizer.rate = 0
        }
        if let park = feederParkTask {
            park.cancel()
            feederParkTask = nil
        }
        feederParkedForPause = false
        _ = await stopFeeder()
        parkedFeed = nil
        steppedFromCache = true
        let gen = nextGeneration()
        synchronizer.setRate(0, time: frame.presentationTime)
        var retagged = DecodedFrame(
            pixelBuffer: frame.pixelBuffer,
            presentationTime: frame.presentationTime,
            duration: frame.duration,
            generation: gen,
            decoder: frame.decoder,
            concealedErrors: frame.concealedErrors
        )
        retagged.details = frame.details
        retagged.packetIsKeyframe = frame.packetIsKeyframe
        retagged.decodeDurationNanos = frame.decodeDurationNanos
        guard let output = shared.videoOutput.withLock({ $0 }) else { return nil }
        let outcome = await output.presentImmediately(retagged, generation: gen)
        guard outcome == .enqueued || outcome == .enqueuedWithDecodeFailures else { return nil }
        shared.lastLandedFrame.withLock { $0 = retagged }
        shared.recentFrames.withLock { $0 = [retagged] }
        videoObservation?.presented(retagged)
        shared.frameObserver.withLock { $0 }?.call(retagged)
        subtitlePresenter.update { settings in
            settings.holding = false
            settings.scrubTime = nil
        }
        setState(.paused)
        return state
    }
}

/// Copied before av_frame_unref, and only for clients requesting per-picture metadata.
package final class FrameDetails: Sendable {
    package let pts: Int64?
    package let duration: Int64
    package let flags: Int32
    package let repeatPict: Int32
    package let pictureType: AVPictureType
    package let color: VideoColor
    package let chromaLocation: AVChromaLocation
    package let bitDepth: Int

    init(_ frame: UnsafePointer<AVFrame>, fallback: VideoColor) {
        let value = frame.pointee
        pts = value.pts == reel_av_nopts() ? nil : value.pts
        duration = value.duration
        flags = value.flags
        repeatPict = value.repeat_pict
        pictureType = value.pict_type
        color = VideoColor(frame: frame).filling(from: fallback)
        chromaLocation = value.chroma_location
        bitDepth = av_pix_fmt_desc_get(AVPixelFormat(rawValue: value.format)).map { Int($0.pointee.comp.0.depth) } ?? 0
    }
}

/// FFmpeg's file protocol uses a 32 KiB buffer even on mounted shares, and
/// "blocksize" only sets an upper bound. Keep the native protocol (including
/// interrupts and seeks) and coalesce small demux reads through a larger AVIO.
/// The owning MediaSource closes the format before releasing this custom pb.
final class BufferedFileInput {
    private var file: UnsafeMutablePointer<AVIOContext>?
    private(set) var buffer: UnsafeMutablePointer<AVIOContext>?

    init?(path: String, interrupt: AVIOInterruptCB) {
        var callback = interrupt
        guard avio_open2(&file, path, AVIO_FLAG_READ, &callback, nil) >= 0, let file else { return nil }
        let capacity = 256 * 1_024
        guard let memory = av_malloc(capacity) else { return nil }
        buffer = avio_alloc_context(memory.assumingMemoryBound(to: UInt8.self), Int32(capacity), 0, file, {
            opaque, bytes, count in
            avio_read(opaque?.assumingMemoryBound(to: AVIOContext.self), bytes, count)
        }, nil, { opaque, offset, whence in
            let file = opaque?.assumingMemoryBound(to: AVIOContext.self)
            return whence == AVSEEK_SIZE ? avio_size(file) : avio_seek(file, offset, whence)
        })
        if buffer == nil {
            av_free(memory)
            return nil
        }
    }

    deinit {
        av_free(buffer?.pointee.buffer)
        avio_context_free(&buffer)
        avio_closep(&file)
    }
}
