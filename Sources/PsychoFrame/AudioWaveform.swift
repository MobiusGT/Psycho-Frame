import Accelerate
import CoreMedia
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

/// Sample statistics for one waveform bucket, across all channels.
public struct AudioPeakBucket: Sendable, Hashable {
    /// Lowest sample value in the bucket.
    public let min: Float
    /// Highest sample value in the bucket.
    public let max: Float
    /// Root mean square of the bucket's samples.
    public let rms: Float
}

/// Waveform peaks for one audio track, in equal-length buckets.
public struct AudioWaveformPeaks: Sendable, Hashable {
    /// Peak buckets in timeline order.
    public let buckets: [AudioPeakBucket]
    /// Absolute container stream index of the measured track.
    public let trackIndex: Int
    /// Sample rate of the decoded track, in hertz.
    public let sampleRate: Int
    /// First audible sample, in the original stream ticks when exactly representable.
    public let startTime: RationalTime
    /// Time covered by all buckets together.
    public let duration: RationalTime
}

extension PsychoFrameTools {
    /// Decodes `trackIndex` (or the default audio track) off the clock into `bucketCount` peak buckets.
    /// Throws ``TimelineError/invalidArgument`` when `bucketCount` is outside `1...10_000_000`.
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
              let codecpar = stream.pointee.codecpar,
              codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO else { throw TimelineError.invalidTrack }
        self.reader = reader
        track = index
        decoder = try AudioDecoder(stream: stream)
        base = Rational(stream.pointee.time_base.num, stream.pointee.time_base.den)
    }

    func scan(_ visit: (DecodedAudioBuffer) throws -> Bool) throws {
        var priming = PCMPriming()
        while let packet = try reader.readPacket() {
            try Task.checkCancellation()
            guard packet.streamIndex == track else { continue }
            for buffer in try priming.decode(packet, audio: self) {
                if try !visit(buffer) { return }
            }
        }
        for buffer in try decoder.finish() {
            if try !visit(buffer) { return }
        }
    }

    func startTime(first: Int64, rate rate32: Int32) -> RationalTime {
        let sampleBase = Rational(1, rate32)
        let stamp = RationalTime(rawPTS: first, timebase: sampleBase)
        // A Matroska millisecond tick can fall between two samples at 44.1 kHz.
        // Preserve the original stamp if it maps to the first audible sample. A codec
        // pre-skip or edit list can instead put that sample after the stream origin.
        let start: RationalTime
        if base.num > 0, base.den > 0, let pts = reader.stream(track)?.pointee.start_time, pts != reel_av_nopts(),
           av_rescale_q(pts, AVRational(num: base.num, den: base.den), AVRational(num: 1, den: rate32)) == first {
            start = RationalTime(rawPTS: pts, timebase: base)
        } else {
            start = RationalTime.ticks(stamp.cmTime, in: base).map { RationalTime(rawPTS: $0, timebase: base) } ?? stamp
        }
        return start
    }

    func peaks(count: Int) throws -> AudioWaveformPeaks {
        // Container durations can include another track's tail or codec priming. Measure the
        // actual decoded span, then stream into fixed storage instead of retaining a movie of PCM.
        var first: Int64?
        var last = Int128.min
        var rate = 0
        try scan { block in
            guard block.frameCount > 0, block.channelCount > 0 else { return true }
            guard Int128(block.startSample) + Int128(block.frameCount) > 0 else { return true }
            if first == nil { first = max(0, block.startSample); rate = block.sampleRate }
            guard rate == block.sampleRate, rate > 0 else { throw EngineError.decoderFailed("Changing audio sample rate") }
            last = max(last, Int128(block.startSample) + Int128(block.frameCount))
            return true
        }
        guard let first, rate > 0, let rate32 = Int32(exactly: rate),
              let span = Int64(exactly: last - Int128(first)), span > 0 else { throw EngineError.noPlayableStream }
        let sampleBase = Rational(1, rate32)
        let start = startTime(first: first, rate: rate32)
        try reader.rewind()
        decoder.reset(dropBefore: nil)
        var buckets = Array(repeating: PeakAccumulator(), count: count)
        try scan { block in
            let channels = block.channelCount
            guard block.frameCount > 0, channels > 0 else { return true }
            let pcm = block.interleavedSamples()
            guard pcm.count == block.frameCount * channels else { throw EngineError.decoderFailed("Missing PCM") }
            var frame = 0
            while frame < block.frameCount {
                let offset128 = Int128(block.startSample) + Int128(frame) - Int128(first)
                guard offset128 >= 0, offset128 < Int128(span) else { frame += 1; continue }
                let index = Int(offset128 * Int128(count) / Int128(span))
                let upper = (Int128(index + 1) * Int128(span) + Int128(count - 1)) / Int128(count)
                let step = Int(min(Int128(block.frameCount - frame), max(1, upper - offset128)))
                let end = frame + step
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
        guard !samples.isEmpty else { return }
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
