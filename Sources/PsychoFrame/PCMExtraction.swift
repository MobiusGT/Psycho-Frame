import CoreMedia
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

/// Output channel selection for off-clock extraction.
public enum PCMChannelLayoutMode: Sendable {
    /// Average the non-LFE channels into one signal.
    case mono
    /// Preserve the decoded order and all channels.
    case native
}

/// Scalar format of interleaved output samples.
public enum PCMSampleFormat: Sendable {
    /// Floating point with unclipped headroom.
    case float32
    /// Signed, saturated 16-bit integers.
    case int16
}

/// Owned interleaved samples, in frame-major order.
public enum PCMSamples: Sendable, Equatable {
    /// Normalized floating-point samples.
    case float32([Float])
    /// Signed linear PCM, with -32768 representing -1.
    case int16([Int16])

    var floats: [Float] {
        switch self {
        case .float32(let values): values
        case .int16(let values): values.map { Float($0) / 32768 }
        }
    }
}

/// An off-clock audio selection. Range endpoints are rounded to the nearest output
/// sample boundary, with the upper boundary marking the end of the last frame.
public struct PCMExtractionRequest: Sendable {
    /// File, selected DVD title or selected Blu-ray playlist.
    public let source: MediaSource
    /// Absolute container stream index, or nil for the default audio stream.
    public let audioTrackIndex: Int?
    /// Presentation time boundaries, or nil for all audible frames.
    public let timeRange: ClosedRange<RationalTime>?
    /// Output frames per second.
    public let targetSampleRate: Int
    /// Mono mix or native order.
    public let channelLayout: PCMChannelLayoutMode
    /// Output representation.
    public let sampleFormat: PCMSampleFormat
    /// Maximum number of frames returned per pull.
    public let chunkFrameCount: Int

    /// Selects a track and optional rational interval.
    public init(source: MediaSource, audioTrackIndex: Int? = nil, timeRange: ClosedRange<RationalTime>? = nil,
                targetSampleRate: Int = 48_000, channelLayout: PCMChannelLayoutMode = .native,
                sampleFormat: PCMSampleFormat = .float32, chunkFrameCount: Int = 4096) {
        self.source = source
        self.audioTrackIndex = audioTrackIndex
        self.timeRange = timeRange
        self.targetSampleRate = targetSampleRate
        self.channelLayout = channelLayout
        self.sampleFormat = sampleFormat
        self.chunkFrameCount = chunkFrameCount
    }

    /// Selects a presentation interval in seconds, retaining nanosecond precision.
    public init(source: MediaSource, audioTrackIndex: Int? = nil, timeRangeSeconds: ClosedRange<Double>,
                targetSampleRate: Int = 48_000, channelLayout: PCMChannelLayoutMode = .native,
                sampleFormat: PCMSampleFormat = .float32, chunkFrameCount: Int = 4096) throws {
        func time(_ seconds: Double) throws -> RationalTime {
            guard let ticks = Int64(exactly: (seconds * 1e9).rounded()) else { throw TimelineError.invalidArgument }
            return RationalTime(rawPTS: ticks, timebase: Rational(1, 1_000_000_000))
        }
        let range = try time(timeRangeSeconds.lowerBound)...time(timeRangeSeconds.upperBound)
        self.init(source: source, audioTrackIndex: audioTrackIndex, timeRange: range, targetSampleRate: targetSampleRate,
                  channelLayout: channelLayout, sampleFormat: sampleFormat, chunkFrameCount: chunkFrameCount)
    }
}

/// Cumulative timing observations through the current pull.
public struct PCMTimingProvenance: Sendable {
    /// Exact output frame count per channel delivered so far.
    public internal(set) var sampleCount = 0
    /// True when neither coarse timestamps nor sample-grid rounding affected placement.
    public var hasExactBoundaries: Bool { uncertaintySamples == 0 }
    /// Leading codec skip in source frames, before conversion.
    public internal(set) var encoderDelayTrim = 0
    /// Source frames discarded before presentation time zero.
    public internal(set) var negativePTSTrim = 0
    /// Maximum buffered delay in output frames compensated by continuous placement and drain.
    public internal(set) var resamplerLatencySamples = 0
    /// Discontinuities filled with silence.
    public internal(set) var gapCount = 0
    /// Discontinuities whose repeated prefix was discarded.
    public internal(set) var overlapCount = 0
    /// Ordered speaker names. A question mark indicates an inferred or unknown channel.
    public internal(set) var channelLayout: [String] = []
    /// Maximum timestamp or rounding uncertainty in output samples, infinite for missing PTS.
    public internal(set) var uncertaintySamples = 0.0
    /// Timing uncertainty expressed in seconds.
    public var uncertaintySeconds: Double { uncertaintySamples / Double(rate) }
    let rate: Int
}

/// A bounded in-memory PCM extraction.
public struct PCMBuffer: Sendable {
    /// Owned interleaved output.
    public let samples: PCMSamples
    /// Output rate in hertz.
    public let sampleRate: Int
    /// Scalars in each frame.
    public let channelCount: Int
    /// Exact number of frames.
    public var frameCount: Int { timingProvenance.sampleCount }
    /// First returned sample on the presentation timeline.
    public let actualStartTime: RationalTime
    /// First returned sample in seconds.
    public var actualStartSeconds: Double { actualStartTime.cmTime.seconds }
    /// Exact interval occupied by the returned frames.
    public var duration: RationalTime { RationalTime(rawPTS: Int64(frameCount), timebase: Rational(1, Int32(sampleRate))) }
    /// Placement and conversion observations for the selection.
    public let timingProvenance: PCMTimingProvenance
}

/// One contiguous part of the requested output.
public struct PCMChunk: Sendable {
    /// Presentation time of the first frame.
    public let startTime: RationalTime
    /// Zero-based frame offset relative to the first returned chunk.
    public let sampleIndex: Int
    /// Number of complete interleaved frames.
    public let frameCount: Int
    /// Output frames per second.
    public let sampleRate: Int
    /// Number of scalars per frame.
    public let channelCount: Int
    /// Owned interleaved output.
    public let samples: PCMSamples
    /// Cumulative observations including this chunk.
    public let timingProvenance: PCMTimingProvenance
}

/// Mono float samples for off-clock signal comparison.
public struct AudioProbeBuffer: Sendable {
    /// Unclipped mono waveform.
    public let samples: [Float]
    /// Samples per second.
    public let sampleRate: Int
    /// Presentation time of the first returned sample.
    public let actualStartTime: RationalTime
    /// Start on the source timeline in seconds.
    public var actualStartSeconds: Double { actualStartTime.cmTime.seconds }
    /// Measured sample duration.
    public let duration: RationalTime
    /// Placement uncertainty and trim information.
    public let timingProvenance: PCMTimingProvenance
}

extension PsychoFrameTools {
    /// Opens the reader on first demand and decodes only enough PCM for each pull.
    public static func streamPCM(_ request: PCMExtractionRequest) -> AsyncThrowingStream<PCMChunk, Error> {
        let cursor = PCMCursor(request: request)
        return AsyncThrowingStream(unfolding: {
            let job = Task(priority: .background) { try await cursor.next() }
            return try await withTaskCancellationHandler {
                let chunk = try await job.value
                try Task.checkCancellation()
                return chunk
            } onCancel: {
                job.cancel()
                cursor.interrupt.abort()
            }
        })
    }

    /// Collects the requested interval in memory. Use streamPCM for long tracks.
    /// Throws when no playable frames fall inside the interval.
    public static func extractPCM(_ request: PCMExtractionRequest) async throws -> PCMBuffer {
        var floats: [Float] = []
        var integers: [Int16] = []
        var start: RationalTime?
        var timing: PCMTimingProvenance?
        for try await chunk in streamPCM(request) {
            try Task.checkCancellation()
            if start == nil { start = chunk.startTime }
            timing = chunk.timingProvenance
            switch chunk.samples {
            case .float32(let samples): floats.append(contentsOf: samples)
            case .int16(let samples): integers.append(contentsOf: samples)
            }
        }
        try Task.checkCancellation()
        guard let start, let timing else { throw EngineError.noPlayableStream }
        return PCMBuffer(samples: request.sampleFormat == .float32 ? .float32(floats) : .int16(integers),
                         sampleRate: request.targetSampleRate, channelCount: timing.channelLayout.count,
                         actualStartTime: start, timingProvenance: timing)
    }

    /// Extracts a mono floating-point probe starting at the given time, with duration in seconds.
    public static func extractAudioProbe(source: MediaSource, at seconds: Double, duration: Double,
                                         sampleRate: Int = 12_000, trackIndex: Int? = nil) async throws -> AudioProbeBuffer {
        guard seconds.isFinite, duration.isFinite, duration > 0 else { throw TimelineError.invalidArgument }
        let buffer = try await extractPCM(PCMExtractionRequest(
            source: source, audioTrackIndex: trackIndex, timeRangeSeconds: seconds...(seconds + duration),
            targetSampleRate: sampleRate, channelLayout: .mono
        ))
        return AudioProbeBuffer(samples: buffer.samples.floats, sampleRate: sampleRate,
                                actualStartTime: buffer.actualStartTime, duration: buffer.duration,
                                timingProvenance: buffer.timingProvenance)
    }
}

private actor PCMCursor {
    let request: PCMExtractionRequest
    nonisolated let interrupt = ReadInterrupt()
    private var session: PCMSession?
    private var ended = false

    init(request: PCMExtractionRequest) { self.request = request }

    func next() throws -> PCMChunk? {
        guard !ended else { return nil }
        do {
            try Task.checkCancellation()
            if session == nil {
                guard (1...1_048_576).contains(request.chunkFrameCount),
                      (1...768_000).contains(request.targetSampleRate) else { throw TimelineError.invalidArgument }
                let reader = try request.source.openEngineReader(interrupt: interrupt, trackLog: false, dvdCSSLibraryPath: nil)
                session = PCMSession(try AudioReader(reader, request.audioTrackIndex), request)
            }
            let output = try session?.pull()
            try Task.checkCancellation()
            if output == nil { ended = true; session = nil }
            return output
        } catch {
            ended = true
            session = nil
            try Task.checkCancellation()
            throw error
        }
    }
}

// AudioDecoder applies packet skips (including carried skips) and native Opus
// pre-skip. Supply absent AAC metadata on a private packet reference only.
struct PCMPriming {
    private(set) var trim: Int?

    static func skip(_ packet: UnsafePointer<AVPacket>, initialPadding: Int) -> Int {
        var size = 0
        if let data = av_packet_get_side_data(packet, AV_PKT_DATA_SKIP_SAMPLES, &size), size >= 4 {
            let skip = UnsafeRawPointer(data).loadUnaligned(as: UInt32.self).littleEndian
            if skip != 0 { return Int(skip) }
        }
        return max(0, initialPadding)
    }

    mutating func decode(_ packet: Packet, audio: AudioReader) throws -> [DecodedAudioBuffer] {
        guard trim == nil, let parameters = audio.reader.stream(audio.track)?.pointee.codecpar else {
            return try audio.decoder.decode(packet)
        }
        var storage = av_packet_alloc()
        defer { av_packet_free(&storage) }
        guard let copy = storage, packet.reference(into: copy) >= 0 else { throw EngineError.decoderFailed("Packet reference") }
        var padding = Self.skip(UnsafePointer(copy), initialPadding: Int(parameters.pointee.initial_padding))
        if padding == 0, parameters.pointee.codec_id == AV_CODEC_ID_OPUS,
           parameters.pointee.extradata_size >= 12, let extra = parameters.pointee.extradata {
            padding = Int(UInt16(littleEndian: UnsafeRawPointer(extra).loadUnaligned(fromByteOffset: 10, as: UInt16.self)))
        }
        trim = padding
        if parameters.pointee.codec_id == AV_CODEC_ID_AAC, padding > 0,
           Self.skip(UnsafePointer(copy), initialPadding: 0) == 0 {
            var size = 0
            var side = av_packet_get_side_data(copy, AV_PKT_DATA_SKIP_SAMPLES, &size)
            if side == nil || size < 10 {
                side = av_packet_new_side_data(copy, AV_PKT_DATA_SKIP_SAMPLES, 10)
                side?.initialize(repeating: 0, count: 10)
            }
            guard let side else { throw EngineError.decoderFailed("AAC skip metadata") }
            UnsafeMutableRawPointer(side).storeBytes(of: UInt32(padding).littleEndian, as: UInt32.self)
        }
        return try audio.decoder.decode(copy)
    }
}

struct PCMPlacement {
    var end: Int64?

    mutating func place(start: Int64, count: Int, timing: inout PCMTimingProvenance) throws -> (gap: Int, drop: Int) {
        guard let next = Int64(exactly: Int128(start) + Int128(count)) else { throw TimelineError.invalidArgument }
        let previous = end ?? max(0, start)
        let gap = start > previous ? start - previous : 0
        let drop = Int(min(Int128(count), max(0, Int128(previous) - Int128(start))))
        let negative = Int(min(Int128(drop), max(0, -Int128(start))))
        timing.negativePTSTrim += negative
        if gap > 0 { timing.gapCount += 1 }
        if drop > negative { timing.overlapCount += 1 }
        if next > 0 { end = max(previous, next) }
        return (Int(gap), drop)
    }
}

private struct PCMInterval {
    let origin: RationalTime
    let rate: Int32
    let lower: Int
    let upper: Int

    init(origin: RationalTime, request: PCMExtractionRequest, timing: inout PCMTimingProvenance) throws {
        self.origin = origin
        rate = Int32(request.targetSampleRate)
        func index(_ time: RationalTime) throws -> Int {
            let delta = CMTimeSubtract(time.cmTime, origin.cmTime)
            guard delta.isNumeric, delta.timescale > 0 else { throw TimelineError.invalidArgument }
            let scaled = Int128(delta.value) * Int128(request.targetSampleRate)
            let divisor = Int128(delta.timescale)
            guard let result = Int(exactly: (max(0, scaled) + divisor / 2) / divisor) else { throw TimelineError.invalidArgument }
            if scaled % divisor != 0 || delta.hasBeenRounded {
                timing.uncertaintySamples = max(0.5, timing.uncertaintySamples)
            }
            return result
        }
        if let range = request.timeRange {
            lower = try index(range.lowerBound)
            upper = try index(range.upperBound)
        } else {
            lower = 0
            upper = .max
        }
    }

    func time(at index: Int) throws -> RationalTime {
        if index == 0 { return origin }
        let value = CMTimeAdd(origin.cmTime, CMTime(value: Int64(index), timescale: rate))
        guard value.isNumeric, !value.hasBeenRounded else { throw TimelineError.invalidArgument }
        return RationalTime(rawPTS: value.value, timebase: Rational(1, value.timescale))
    }
}

// Each instance lives entirely within one cursor. The resampler sees an
// uninterrupted source grid, including silence at timestamp discontinuities.
private final class PCMConverter {
    private var context: OpaquePointer?
    let channels: Int
    let rate: Int

    init(channels: Int, input: Int, output: Int) throws {
        self.channels = channels
        rate = output
        guard input != output else { return }
        var layout = AVChannelLayout()
        av_channel_layout_default(&layout, Int32(channels))
        defer { av_channel_layout_uninit(&layout) }
        var destination = layout
        guard swr_alloc_set_opts2(&context, &destination, AV_SAMPLE_FMT_FLT, Int32(output),
                                  &layout, AV_SAMPLE_FMT_FLT, Int32(input), 0, nil) >= 0,
              swr_init(context) >= 0 else { throw EngineError.decoderFailed("PCM resampler") }
    }

    deinit { swr_free(&context) }

    func convert(_ input: [Float], timing: inout PCMTimingProvenance) throws -> [Float] {
        guard let context else { return input }
        let frames = Int32(input.count / channels)
        let capacity = swr_get_out_samples(context, frames)
        guard capacity >= 0 else { throw EngineError.decoderFailed("PCM resample capacity") }
        var output = [Float](repeating: 0, count: Int(capacity) * channels)
        let result = output.withUnsafeMutableBytes { bytes -> Int32 in
            var destination = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
            if frames == 0 { return swr_convert(context, &destination, capacity, nil, 0) }
            return input.withUnsafeBytes { source in
                var data = source.baseAddress?.assumingMemoryBound(to: UInt8.self)
                return swr_convert(context, &destination, capacity, &data, frames)
            }
        }
        guard result >= 0 else { throw EngineError.decoderFailed("PCM conversion") }
        timing.resamplerLatencySamples = max(timing.resamplerLatencySamples, Int(swr_get_delay(context, Int64(rate))))
        output.removeLast(output.count - Int(result) * channels)
        return output
    }
}

private final class PCMSession {
    let audio: AudioReader
    let request: PCMExtractionRequest
    var timing: PCMTimingProvenance
    var priming = PCMPriming()
    var placement = PCMPlacement()
    var interval: PCMInterval?
    var converter: PCMConverter?
    var sourceRate = 0
    var speakers: [String] = []
    var decoded: ArraySlice<DecodedAudioBuffer> = []
    var finished = false
    var gap = 0
    var pending: [Float] = []
    var converted: ArraySlice<Float> = []
    var position = 0
    var channels: Int { timing.channelLayout.count }

    init(_ audio: AudioReader, _ request: PCMExtractionRequest) {
        self.audio = audio
        self.request = request
        timing = PCMTimingProvenance(rate: request.targetSampleRate)
    }

    func pull() throws -> PCMChunk? {
        var samples: [Float] = []
        while samples.count < request.chunkFrameCount * channels || samples.isEmpty {
            try Task.checkCancellation()
            if let interval, position >= interval.upper { break }
            if converted.isEmpty {
                guard try refill() else { break }
                continue
            }
            guard let interval else { throw TimelineError.invalidArgument }
            let skip = max(0, interval.lower - position)
            let needed = skip > 0 ? skip : request.chunkFrameCount - samples.count / channels
            let count = min(needed, converted.count / channels, interval.upper - position)
            if skip == 0 { samples.append(contentsOf: converted.prefix(count * channels)) }
            converted.removeFirst(count * channels)
            position += count
        }
        guard !samples.isEmpty, let interval else { return nil }
        let index = timing.sampleCount
        let frames = samples.count / channels
        timing.sampleCount += frames
        let storage: PCMSamples
        switch request.sampleFormat {
        case .float32: storage = .float32(samples)
        case .int16:
            storage = .int16(samples.map { Int16(min(32767, max(-32768, ($0 * 32768).rounded()))) })
        }
        return PCMChunk(startTime: try interval.time(at: position - frames), sampleIndex: index,
                        frameCount: frames, sampleRate: request.targetSampleRate, channelCount: channels,
                        samples: storage, timingProvenance: timing)
    }

    private func refill() throws -> Bool {
        if gap == 0, pending.isEmpty, let block = try nextBlock() {
            try place(block)
            if pending.isEmpty, gap == 0 { return true }
        }
        guard let converter else { return false }
        let input: [Float]
        if gap > 0 {
            let frames = min(gap, 4096)
            gap -= frames
            input = Array(repeating: 0, count: frames * channels)
        } else {
            input = pending
            pending = []
        }
        converted = try converter.convert(input, timing: &timing)[...]
        return !input.isEmpty || !converted.isEmpty
    }

    private func nextBlock() throws -> DecodedAudioBuffer? {
        while decoded.isEmpty, !finished {
            try Task.checkCancellation()
            guard let packet = try audio.reader.readPacket() else {
                finished = true
                decoded = try audio.decoder.finish()[...]
                break
            }
            guard packet.streamIndex == audio.track else { continue }
            if packet.rawPTS == nil { timing.uncertaintySamples = .infinity }
            decoded = try priming.decode(packet, audio: audio)[...]
            timing.encoderDelayTrim = priming.trim ?? 0
        }
        return decoded.popFirst()
    }

    private func place(_ block: DecodedAudioBuffer) throws {
        let count = block.channelCount
        guard count > 0, block.sampleRate > 0 else { throw EngineError.noPlayableStream }
        let step = try placement.place(start: block.startSample, count: block.frameCount, timing: &timing)
        guard step.drop < block.frameCount else { return }
        if interval == nil {
            sourceRate = block.sampleRate
            speakers = channelNames(count)
            timing.channelLayout = request.channelLayout == .native ? speakers : ["FC"]
            let tick = Double(audio.base.num) / Double(audio.base.den)
            if tick * Double(sourceRate) > 1 {
                timing.uncertaintySamples = max(timing.uncertaintySamples, tick * Double(timing.rate) / 2)
            }
            let origin = audio.startTime(first: max(0, block.startSample), rate: Int32(sourceRate))
            interval = try PCMInterval(origin: origin, request: request, timing: &timing)
            converter = try PCMConverter(channels: channels, input: sourceRate, output: timing.rate)
        }
        let data = block.interleavedSamples()
        guard count == speakers.count, sourceRate == block.sampleRate, data.count == block.frameCount * count else {
            throw EngineError.decoderFailed("Changing or invalid PCM format")
        }
        gap = step.gap
        if request.channelLayout == .native || count == 1 {
            pending = step.drop == 0 ? data : Array(data.dropFirst(step.drop * count))
        } else {
            let indices = speakers.indices.filter { !speakers[$0].hasPrefix("LFE") }
            pending = (step.drop..<block.frameCount).map { frame in
                indices.reduce(Float.zero) { $0 + data[frame * count + $1] } / Float(max(1, indices.count))
            }
        }
    }

    private func channelNames(_ count: Int) -> [String] {
        var layout = audio.reader.stream(audio.track)?.pointee.codecpar.pointee.ch_layout ?? AVChannelLayout()
        let inferred = layout.nb_channels != count || layout.order == AV_CHANNEL_ORDER_UNSPEC
        if inferred {
            layout = AVChannelLayout()
            av_channel_layout_default(&layout, Int32(count))
        }
        defer { if inferred { av_channel_layout_uninit(&layout) } }
        return (0..<count).map { index in
            let channel = av_channel_layout_channel_from_index(&layout, UInt32(index))
            var name = [CChar](repeating: 0, count: 32)
            guard av_channel_name(&name, name.count, channel) > 0 else { return "?\(index)" }
            let label = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return inferred && count > 2 ? label + "?" : label
        }
    }
}
