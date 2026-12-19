import CoreMedia
import CReelDeps
import Dispatch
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
        var diagnostics: PlaybackDiagnostics?
        var handler: Handler?
        var colorOverride: ColorOverride?
        var dropped = 0
        var presentationNanos: [UInt64] = []
    }

    let includesFrameDetails: Bool
    var includesPipelineDiagnostics: Bool { pipelineEnabled }

    private let metal: MetalSession?
    private let pipelineEnabled: Bool
    private let clock: (@Sendable () -> CMTime)?
    private let state = Mutex(State())

    init?(_ configuration: PsychoFrameConfiguration, metal: MetalSession? = nil, clock: (@Sendable () -> CMTime)? = nil) {
        self.metal = metal
        includesFrameDetails = configuration.isEnabled(.frameTelemetry)
        pipelineEnabled = configuration.isEnabled(.pipelineTelemetry)
        self.clock = pipelineEnabled ? clock : nil
        guard includesFrameDetails || pipelineEnabled || metal != nil else { return nil }
    }

    var latest: FrameMetadata? { state.withLock { $0.frame } }
    var pipeline: ActivePipelineInfo? { state.withLock { $0.pipeline } }
    var diagnostics: PlaybackDiagnostics? { state.withLock { $0.diagnostics } }

    func setHandler(_ handler: Handler?) {
        if includesFrameDetails { state.withLock { $0.handler = handler } }
    }

    func setColorOverride(_ override: ColorOverride?) {
        state.withLock { state in
            state.colorOverride = override
            if pipelineEnabled, let current = state.pipeline, let baseColor = state.frame?.color ?? state.stream?.color {
                state.pipeline = ActivePipelineInfo(
                    decoderName: current.decoderName,
                    isHardwareAccelerated: current.isHardwareAccelerated,
                    codedSize: current.codedSize,
                    pixelFormat: current.pixelFormat,
                    colorSpaceSummary: baseColor.applying(override).summary,
                    droppedFrames: state.dropped
                )
            }
        }
    }

    func started(_ decoder: any VideoDecoding, parameters: CodecParameters, format: VideoFormat) {
        let chroma = parameters.pointer.pointee.chroma_location
        let dolbyVision = DolbyVisionProbe.config(codecParameters: parameters.pointer)
        let stream = Stream(
            timebase: parameters.timeBase, start: parameters.startPTS ?? 0,
            color: ColorMetadata(format.color, chroma: chroma, depth: format.bitDepth, dolbyVision: dolbyVision),
            chroma: chroma, fieldOrder: format.fieldOrder,
            decoderName: (decoder as? SoftwareVideoDecoder)?.codecName ?? "VideoToolbox (\(format.codecName))",
            hardware: pipelineEnabled && (decoder as? VTVideoDecoder)?.usesHardware == true
        )
        metal?.state.withLock { $0.hardware = decoder is VTVideoDecoder }
        state.withLock { $0.stream = stream }
    }

    func presented(_ frame: DecodedFrame) {
        guard let stream = state.withLock({ $0.stream }) else { return }
        let metadata = includesFrameDetails ? metadata(frame, stream: stream) : nil
        if let metal, let sample = metadata ?? self.metadata(frame, stream: stream) {
            metal.presented(frame, metadata: sample)
            if !pipelineEnabled && !includesFrameDetails { return }
        }
        let nowNanos = pipelineEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        let clockTime = pipelineEnabled ? clock?() : nil
        let handler = state.withLock { state -> Handler? in
            if pipelineEnabled {
                let effectiveColor = (metadata?.color ?? stream.color).applying(state.colorOverride)
                state.pipeline = ActivePipelineInfo(
                    decoderName: stream.decoderName, isHardwareAccelerated: stream.hardware,
                    codedSize: VideoSize(width: frame.width, height: frame.height), pixelFormat: frame.pixelFormat,
                    colorSpaceSummary: effectiveColor.summary, droppedFrames: state.dropped
                )
                state.presentationNanos.append(nowNanos)
                let windowStart = nowNanos > 2_000_000_000 ? nowNanos &- 2_000_000_000 : 0
                while state.presentationNanos.count > 30 || (state.presentationNanos.count > 2 && state.presentationNanos[0] < windowStart) {
                    state.presentationNanos.removeFirst()
                }
                let effectiveFPS: Double
                if state.presentationNanos.count >= 2,
                   let first = state.presentationNanos.first,
                   let last = state.presentationNanos.last,
                   last > first {
                    let spanSeconds = Double(last &- first) / 1_000_000_000.0
                    effectiveFPS = spanSeconds > 0 ? Double(state.presentationNanos.count - 1) / spanSeconds : 0
                } else {
                    effectiveFPS = 0
                }
                let decodeMs = frame.decodeDurationNanos.map { Double($0) / 1_000_000.0 }
                    ?? state.diagnostics?.lastDecodeTimeMs
                    ?? 0
                let syncOffsetMs: Double
                if let clockTime, clockTime.isNumeric, frame.presentationTime.isNumeric {
                    syncOffsetMs = (frame.presentationTime.seconds - clockTime.seconds) * 1_000.0
                } else {
                    syncOffsetMs = 0
                }
                state.diagnostics = PlaybackDiagnostics(
                    droppedFrameCount: state.dropped,
                    lastDecodeTimeMs: decodeMs,
                    effectiveFPS: effectiveFPS,
                    avSyncOffsetMs: syncOffsetMs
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
            if state.diagnostics != nil {
                state.diagnostics?.droppedFrameCount = state.dropped
            } else {
                state.diagnostics = PlaybackDiagnostics(droppedFrameCount: state.dropped)
            }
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
                          depth: $0.bitDepth, dolbyVision: stream.color.dolbyVision)
        } ?? stream.color
        return FrameMetadata(
            pts: RationalTime(rawPTS: pts, startPTS: stream.start, timebase: base),
            duration: duration > 0 ? RationalTime(rawPTS: duration, timebase: base) : nil,
            generation: frame.generation,
            interlaced: details.map { $0.flags & AV_FRAME_FLAG_INTERLACED != 0 } ?? (order != .progressive),
            topFieldFirst: details.map { $0.flags & AV_FRAME_FLAG_TOP_FIELD_FIRST != 0 } ?? (order == .topFirst),
            fieldOrder: order,
            repeatPict: details.map { Int($0.repeatPict) },
            pictureType: details.map { String(UnicodeScalar(UInt8(bitPattern: av_get_picture_type_char($0.pictureType)))) },
            isKeyframe: details.map { $0.flags & AV_FRAME_FLAG_KEY != 0 } ?? (frame.packetIsKeyframe == true),
            color: color
        )
    }
}
