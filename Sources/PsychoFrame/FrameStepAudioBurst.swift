import AVFoundation
import CReelDeps
import ReelCore
import ReelEngine

/// A short slice of decoded audio centered on a stepped frame (requires ``PsychoFrameCapability/frameStepAudioBurst``).
public struct FrameStepAudioBurst: Sendable {
    /// Exact landed frame, before the half-duration centering adjustment.
    public let pts: RationalTime
    /// Interleaved 32-bit float samples.
    public let samples: [Float]
    /// Sample rate in hertz.
    public let sampleRate: Int
    /// Number of interleaved channels.
    public let channelCount: Int
    /// Number of sample frames (samples per channel).
    public var frameCount: Int { samples.count / channelCount }
    /// Length of the burst.
    public var duration: Duration { .seconds(Double(frameCount) / Double(sampleRate)) }
    let buffer: DecodedAudioBuffer?
}

extension AudioReader {
    func burst(pts: RationalTime, offset: CMTime?, duration: Duration) throws -> FrameStepAudioBurst? {
        let rate = decoder.sampleRate
        let channels = decoder.channelCount
        guard rate > 0, channels > 0, duration > .zero, duration <= .seconds(2) else { return nil }
        let frames = max(1, Int((duration.interval * Double(rate)).rounded()))
        let streamStart = reader.stream(track)?.pointee.start_time ?? reel_av_nopts()
        let origin = RationalTime(rawPTS: streamStart == reel_av_nopts() ? 0 : streamStart, timebase: base).cmTime
        let center = offset.map { origin + pts.cmTime - $0 } ?? pts.rawCMTime
        let first = center.convertScale(Int32(rate), method: .roundHalfAwayFromZero).value - Int64(frames / 2)
        let start = MediaTime(value: first, timeBaseNum: 1, timeBaseDen: Int32(rate))
        let seek = start - max(.milliseconds(100), decoder.preroll)
        if seek > (reader.startTime ?? .zero) { try reader.seek(toKeyframe: seek) }
        var samples = Array(repeating: Float.zero, count: frames * channels)
        try scan { block in
            guard rate == block.sampleRate, channels == block.channelCount else { throw TimelineError.invalidTrack }
            let lower128 = Int128(block.startSample) - Int128(first)
            let upper128 = lower128 + Int128(block.frameCount)
            if upper128 > 0, lower128 < Int128(frames) {
                let pcm = block.interleavedSamples()
                guard pcm.count == block.frameCount * channels else { throw EngineError.decoderFailed("Missing burst PCM") }
                let from = Int(max(0, lower128))
                let to = Int(min(Int128(frames), upper128))
                let srcStart = Int(Int128(from) - lower128)
                let srcEnd = Int(Int128(to) - lower128)
                samples.replaceSubrange((from * channels)..<(to * channels),
                                        with: pcm[(srcStart * channels)..<(srcEnd * channels)])
            }
            return upper128 < Int128(frames)
        }
        let ramp = max(1, min(frames / 2, rate / 200))
        for index in 0..<ramp {
            let gain = Float(index) / Float(ramp)
            for channel in 0..<channels {
                samples[index * channels + channel] *= gain
                samples[(frames - index - 1) * channels + channel] *= gain
            }
        }
        let buffer = try decoder.formatDescription.map {
            try DecodedAudioBuffer.burst(samples: samples, channels: channels, rate: rate, format: $0)
        }
        return FrameStepAudioBurst(pts: pts, samples: samples, sampleRate: rate, channelCount: channels, buffer: buffer)
    }
}

/// The video synchronizer must remain frozen. Use a separate renderer only for audible steps.
@MainActor
final class BurstPlayer {
    private var playback: Task<Void, Never>?

    func play(_ burst: FrameStepAudioBurst, volume: Float = 1.0) {
        stop()
        let engineVolume = Double(min(1.0, max(0.0, volume))) * 100.0
        playback = Task { await Self.render(burst, volume: engineVolume) }
    }

    @concurrent
    private static func render(_ burst: FrameStepAudioBurst, volume: Double) async {
        guard !Task.isCancelled, let buffer = burst.buffer else { return }
        let clock = AVSampleBufferRenderSynchronizer()
        clock.delaysRateChangeUntilHasSufficientMediaData = false
        guard let output = AudioOutput.attach(to: clock, mode: .playback, sharedRoute: false) else { return }
        await output.setVolume(volume)
        _ = await output.enqueueImmediately(buffer)
        if !Task.isCancelled {
            clock.setRate(1, time: .zero)
            try? await Task.sleep(for: burst.duration + .milliseconds(20))
        }
        clock.rate = 0
        await output.stop()
    }

    func stop() {
        playback?.cancel()
        playback = nil
    }
}
