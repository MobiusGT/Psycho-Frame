import Accelerate
import CoreMedia
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

public struct AudioPeakBucket: Sendable, Hashable {
    public let min: Float
    public let max: Float
    public let rms: Float
}

public struct AudioWaveformPeaks: Sendable, Hashable {
    public let buckets: [AudioPeakBucket]
    public let trackIndex: Int
    public let sampleRate: Int
    /// First audible sample, in the original stream ticks when exactly representable.
    public let startTime: RationalTime
    public let duration: RationalTime
}

extension PsychoFrameTools {
    public static func extractWaveformPeaks(
        from source: MediaSource, trackIndex: Int? = nil, bucketCount: Int
    ) async throws -> AudioWaveformPeaks {
        guard (1...10_000_000).contains(bucketCount) else { throw TimelineError.invalidArgument }
        return try await withReader(source) { reader in
            let audio = try AudioReader(reader, trackIndex)
            return try audio.peaks(count: bucketCount)
        }
    }
}

/// Synchronous and confined to a single off-clock reader job.
struct AudioReader {
    let reader: ReelEngine.MediaSource
    let track: Int
    let decoder: AudioDecoder
    let base: Rational

    init(_ reader: ReelEngine.MediaSource, _ index: Int?) throws {
        guard let index = index ?? reader.audioStreamIndex, let stream = reader.stream(index),
              stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO else { throw TimelineError.invalidTrack }
        self.reader = reader
        track = index
        decoder = try AudioDecoder(stream: stream)
        base = Rational(stream.pointee.time_base.num, stream.pointee.time_base.den)
    }

    func scan(_ visit: (DecodedAudioBuffer) throws -> Bool) throws {
        while let packet = try reader.readPacket() {
            try Task.checkCancellation()
            guard packet.streamIndex == track else { continue }
            for buffer in try decoder.decode(packet) {
                if try !visit(buffer) { return }
            }
        }
        for buffer in try decoder.finish() {
            if try !visit(buffer) { return }
        }
    }

    func peaks(count: Int) throws -> AudioWaveformPeaks {
        // Container durations can include another track's tail or codec priming. Measure the
        // actual decoded span, then stream into fixed storage instead of retaining a movie of PCM.
        var first: Int64?
        var last = Int64.min
        var rate = 0
        try scan { block in
            if first == nil { first = block.startSample; rate = block.sampleRate }
            guard rate == block.sampleRate else { throw EngineError.decoderFailed("Changing audio sample rate") }
            last = max(last, block.startSample + Int64(block.frameCount))
            return true
        }
        guard let first, last > first else { throw EngineError.noPlayableStream }
        let span = last - first
        let sampleBase = Rational(1, Int32(rate))
        let stamp = RationalTime(rawPTS: first, timebase: sampleBase)
        // A Matroska millisecond tick can fall between two samples at 44.1 kHz.
        // Preserve the original stamp if it maps to the first audible sample. A codec
        // pre-skip or edit list can instead put that sample after the stream origin.
        let start: RationalTime
        if let pts = reader.stream(track)?.pointee.start_time, pts != reel_av_nopts(),
           av_rescale_q(pts, AVRational(num: base.num, den: base.den), AVRational(num: 1, den: Int32(rate))) == first {
            start = RationalTime(rawPTS: pts, timebase: base)
        } else {
            start = RationalTime.ticks(stamp.cmTime, in: base).map { RationalTime(rawPTS: $0, timebase: base) } ?? stamp
        }
        try reader.rewind()
        decoder.reset(dropBefore: nil)
        var buckets = Array(repeating: PeakAccumulator(), count: count)
        try scan { block in
            let pcm = block.interleavedSamples()
            let channels = block.channelCount
            guard pcm.count == block.frameCount * channels else { throw EngineError.decoderFailed("Missing PCM") }
            var frame = 0
            while frame < block.frameCount {
                let offset = block.startSample + Int64(frame) - first
                guard offset >= 0, offset < span else { frame += 1; continue }
                let index = Int(Int128(offset) * Int128(count) / Int128(span))
                let upper = Int64((Int128(index + 1) * Int128(span) + Int128(count - 1)) / Int128(count))
                let end = min(block.frameCount, frame + Int(upper - offset))
                buckets[index].append(pcm[(frame * channels)..<(end * channels)])
                frame = end
            }
            return true
        }
        return AudioWaveformPeaks(buckets: buckets.map(\.peak), trackIndex: track, sampleRate: rate,
                                  startTime: start, duration: .init(rawPTS: span, timebase: sampleBase))
    }
}

private struct PeakAccumulator {
    var low = Float.infinity
    var high = -Float.infinity
    var squares = 0.0
    var count = 0

    mutating func append(_ samples: ArraySlice<Float>) {
        low = min(low, vDSP.minimum(samples))
        high = max(high, vDSP.maximum(samples))
        squares += Double(vDSP.sumOfSquares(samples))
        count += samples.count
    }

    var peak: AudioPeakBucket {
        guard count > 0 else { return .init(min: 0, max: 0, rms: 0) }
        return .init(min: low, max: high, rms: Float((squares / Double(count)).squareRoot()))
    }
}
