import CReelDeps
import ReelEngine
import Synchronization

/// Only created for requested telemetry. State contains values, never a frame or pixel buffer.
final class PlaybackTelemetry: VideoObservation {
    typealias Handler = @Sendable (FrameMetadata) -> Void

    private struct Stream: Sendable {
        let timebase: Rational
        let start: Int64
        let color: ColorMetadata
        let chroma: AVChromaLocation
        let fieldOrder: FieldOrder
        let decoderName: String
        let hardware: Bool
    }

    private struct State {
        var stream: Stream?
        var frame: FrameMetadata?
        var pipeline: ActivePipelineInfo?
        var handler: Handler?
        var dropped = 0
    }

    let includesFrameDetails: Bool
    private let pipelineEnabled: Bool
    private let state = Mutex(State())

    init?(_ configuration: PsychoFrameConfiguration) {
        includesFrameDetails = configuration.isEnabled(.frameTelemetry)
        pipelineEnabled = configuration.isEnabled(.pipelineTelemetry)
        guard includesFrameDetails || pipelineEnabled else { return nil }
    }

    var latest: FrameMetadata? { state.withLock { $0.frame } }
    var pipeline: ActivePipelineInfo? { state.withLock { $0.pipeline } }

    func setHandler(_ handler: Handler?) {
        if includesFrameDetails { state.withLock { $0.handler = handler } }
    }

    func started(_ decoder: any VideoDecoding, parameters: CodecParameters, format: VideoFormat) {
        let chroma = parameters.pointer.pointee.chroma_location
        let stream = Stream(
            timebase: parameters.timeBase, start: parameters.startPTS ?? 0,
            color: ColorMetadata(format.color, chroma: chroma, depth: format.bitDepth),
            chroma: chroma, fieldOrder: format.fieldOrder,
            decoderName: (decoder as? SoftwareVideoDecoder)?.codecName ?? "VideoToolbox (\(format.codecName))",
            hardware: pipelineEnabled && (decoder as? VTVideoDecoder)?.usesHardware == true
        )
        state.withLock { $0.stream = stream }
    }

    func presented(_ frame: DecodedFrame) {
        guard let stream = state.withLock({ $0.stream }) else { return }
        let metadata = includesFrameDetails ? metadata(frame, stream: stream) : nil
        let handler = state.withLock { state -> Handler? in
            if pipelineEnabled {
                state.pipeline = ActivePipelineInfo(
                    decoderName: stream.decoderName, isHardwareAccelerated: stream.hardware,
                    codedSize: VideoSize(width: frame.width, height: frame.height), pixelFormat: frame.pixelFormat,
                    colorSpaceSummary: (metadata?.color ?? stream.color).summary, droppedFrames: state.dropped
                )
            }
            state.frame = metadata
            return state.handler
        }
        // Host code may synchronously inspect the snapshot.
        if let metadata { handler?(metadata) }
    }

    func dropped() {
        guard pipelineEnabled else { return }
        state.withLock { state in
            state.dropped += 1
            state.pipeline?.droppedFrames = state.dropped
        }
    }

    private func metadata(_ frame: DecodedFrame, stream: Stream) -> FrameMetadata? {
        let details = frame.details
        let base = stream.timebase
        guard let pts = details?.pts ?? RationalTime.ticks(frame.presentationTime, in: base) else { return nil }
        let duration = details?.duration ?? RationalTime.ticks(frame.duration, in: base) ?? 0
        let order = Deinterlacer.fieldOrder(of: frame, stream: stream.fieldOrder)
        let color = details.map {
            ColorMetadata($0.color, chroma: $0.chromaLocation == AVCHROMA_LOC_UNSPECIFIED ? stream.chroma : $0.chromaLocation,
                          depth: $0.bitDepth)
        } ?? stream.color
        return FrameMetadata(
            pts: RationalTime(rawPTS: pts, startPTS: stream.start, timebase: base),
            duration: duration > 0 ? RationalTime(rawPTS: duration, timebase: base) : nil,
            generation: frame.generation,
            interlaced: details.map { $0.flags & AV_FRAME_FLAG_INTERLACED != 0 } ?? (order != .progressive),
            topFieldFirst: details.map { $0.flags & AV_FRAME_FLAG_TOP_FIELD_FIRST != 0 } ?? (order == .topFirst),
            repeatPict: details.map { Int($0.repeatPict) },
            pictureType: details.map { String(UnicodeScalar(UInt8(bitPattern: av_get_picture_type_char($0.pictureType)))) },
            isKeyframe: details.map { $0.flags & AV_FRAME_FLAG_KEY != 0 } ?? (frame.packetIsKeyframe == true),
            color: color
        )
    }
}
