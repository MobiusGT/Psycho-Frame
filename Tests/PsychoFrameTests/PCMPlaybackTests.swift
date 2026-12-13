import AVFoundation
import CReelDeps
import Foundation
@testable import PsychoFrame
import ReelEngine
import Synchronization
import Testing

private struct PCMFixture: Sendable, CustomTestStringConvertible {
    let codec: String
    let container: String
    let channels: Int
    let rate: Int
    var seconds: Int { codec == "pcm_dvd" ? 4 : 1 }
    var testDescription: String { "\(codec) \(channels)ch \(rate) Hz \(container)" }

    static let cases = [
        PCMFixture(codec: "pcm_u8", container: "wav", channels: 2, rate: 48_000),
        PCMFixture(codec: "pcm_s16le", container: "wav", channels: 2, rate: 48_000),
        PCMFixture(codec: "pcm_s24le", container: "mkv", channels: 6, rate: 48_000),
        PCMFixture(codec: "pcm_s24le", container: "mkv", channels: 8, rate: 96_000),
        PCMFixture(codec: "pcm_s32le", container: "mkv", channels: 8, rate: 96_000),
        PCMFixture(codec: "pcm_f32le", container: "mkv", channels: 2, rate: 48_000),
        PCMFixture(codec: "pcm_dvd", container: "vob", channels: 6, rate: 48_000),
        PCMFixture(codec: "pcm_bluray", container: "m2ts", channels: 6, rate: 96_000),
        PCMFixture(codec: "pcm_bluray", container: "m2ts", channels: 8, rate: 96_000)
    ]

    func make(in files: Fixtures) async throws -> URL {
        // Distinct amplitudes expose channel swaps, missing planes and incorrect bit shifts.
        let tones = (1...channels).map { "\(Double($0) / 20)*sin(2*PI*500*t)" }.joined(separator: "|")
        let surround = codec == "pcm_bluray" ? "5.1(side)" : "5.1"
        let layout = channels == 8 ? "7.1" : channels == 6 ? surround : "stereo"
        var args = ["-f", "lavfi", "-i", "aevalsrc=\(tones):s=\(rate):d=\(seconds):c=\(layout)"]
        if container != "wav" {
            args += ["-f", "lavfi", "-i", "testsrc2=s=96x64:d=\(seconds):r=25", "-map", "1:v", "-map", "0:a",
                     "-c:v", container == "mkv" ? "ffv1" : "mpeg2video", "-g", "5"]
        }
        // FFmpeg 9's 7.1 Blu-ray encoder writes the low 24 bits of S32. Use its
        // correct 16-bit path for 7.1 and exercise 24-bit Blu-ray with 5.1(side).
        if codec == "pcm_dvd" || codec == "pcm_bluray" { args += ["-sample_fmt", channels == 8 ? "s16" : "s32"] }
        return try await files.make("pcm.\(container)", args + ["-c:a", codec])
    }
}

extension MediaLoadingTests {
    @Test(arguments: PCMFixture.cases)
    @MainActor fileprivate func pcmDecodeWaveformAndPlayback(_ fixture: PCMFixture) async throws {
        let files = try Fixtures()
        defer { withExtendedLifetime(files) {} }
        let source = MediaSource.file(try await fixture.make(in: files))
        let probe = try await PsychoFrameTools.probe(source)
        let track = try #require(probe.audioTracks.first)
        #expect(track.codec == fixture.codec)
        #expect(track.channels == fixture.channels)
        #expect(track.sampleRate == fixture.rate)

        let burst = try await PsychoFrameTools.withReader(source) { reader in
            let audio = try AudioReader(reader, nil)
            var next: Int64?
            var count = 0
            var changes = 0
            var gaps = 0
            try audio.scan { block in
                if block.startsNewFormat { changes += 1 }
                if let next, next != block.startSample { gaps += 1 }
                next = block.startSample + Int64(block.frameCount)
                count += block.frameCount
                return true
            }
            #expect(changes == 0)
            #expect(gaps == 0)
            #expect(abs(count - fixture.rate * fixture.seconds) < fixture.rate / 100)
            #expect(audio.decoder.channelLabels.count == fixture.channels)
            try reader.rewind()
            audio.decoder.reset(dropBefore: nil)
            return try audio.burst(pts: .init(milliseconds: Double(fixture.seconds * 300)), offset: .zero, duration: .milliseconds(60))
        }
        let decoded = try #require(burst)
        #expect(decoded.frameCount == fixture.rate * 60 / 1_000)
        for channel in 0..<fixture.channels {
            let samples = stride(from: channel, to: decoded.samples.count, by: fixture.channels)
            let peak = samples.map { abs(decoded.samples[$0]) }.max() ?? 0
            #expect(abs(peak - Float(channel + 1) / 20) < 0.009)
        }
        let peaks = try await PsychoFrameTools.extractWaveformPeaks(from: source, bucketCount: 8)
        #expect(peaks.sampleRate == fixture.rate)
        #expect(peaks.buckets.allSatisfy { $0.rms > 0.01 && $0.max > 0 && $0.min < 0 })

        // The test process suppresses the engine's hardware route. Observe real post-seek
        // playback buffers, then check receiver acceptance on a frozen, muted synchronizer.
        let player = PsychoFrameController(configuration: .init(decoderPolicy: .forceSoftwareRaw))
        await player.setMuted(true)
        try await player.load(source)
        let engine = try #require(player.engine)
        #expect(await engine.audioCodecName == fixture.codec)
        let observed = Mutex<[UInt64: DecodedAudioBuffer]>([:])
        await engine.setAudioObserver { block, generation in
            observed.withLock { if $0[generation] == nil { $0[generation] = block } }
        }
        await player.setVolume(0.5)
        await player.setRate(1.25)
        await player.play()
        try await player.seek(CMTime(value: Int64(fixture.seconds * 3), timescale: 5))
        let generation = await player.clock.generation
        try await waitForTimeline { observed.withLock { $0[generation] != nil } }
        let block = try #require(observed.withLock { $0[generation] })
        #expect(block.channelCount == fixture.channels)
        #expect(block.sampleRate == fixture.rate)
        let playbackPeak = block.interleavedSamples().map(abs).max() ?? 0
        #expect(abs(playbackPeak - Float(fixture.channels) / 20) < 0.009)
        #expect(await engine.isAudioMuted)
        #expect(await engine.audioVolume == 50)
        await player.close()

        let clock = AVSampleBufferRenderSynchronizer()
        let renderer = AVSampleBufferAudioRenderer()
        renderer.volume = 0
        renderer.isMuted = true
        let receiver = clock.sampleBufferReceiver(adding: renderer)
        switch receiver.enqueueImmediately(block.sampleBuffer) {
        case .enqueued, .enqueuedWithSuggestedFlush: break
        default: Issue.record("Renderer rejected \(fixture.codec)")
        }
        receiver.flush()
    }
}

extension MediaLoadingTests {
    @Test func planarAndPackedDiscChannelOrder() throws {
        // Hand-coded LPCM avoids relying on the fixture encoder's 7.1 truncation.
        let bluRay: [UInt8] = [0, 24, 0xB4, 0xC0] + [1, 2, 3, 7, 5, 6, 8, 4].flatMap { [UInt8($0 * 8), 0, 0] }
        let surround = try decodePacket(bluRay, codec: AV_CODEC_ID_PCM_BLURAY, channels: 8)
        #expect(surround.sampleRate == 96_000)
        #expect(surround.interleavedSamples() == (1...8).map { Float($0) / 16 })
        let planar = try decodePacket([0, 64, 0, 32, 0, 192, 0, 224], codec: AV_CODEC_ID_PCM_S16LE_PLANAR, channels: 2)
        #expect(planar.interleavedSamples() == [0.5, -0.5, 0.25, -0.25])
    }

    private func decodePacket(_ bytes: [UInt8], codec: AVCodecID, channels: Int) throws -> DecodedAudioBuffer {
        var params = avcodec_parameters_alloc()
        var packet = av_packet_alloc()
        defer {
            avcodec_parameters_free(&params)
            av_packet_free(&packet)
        }
        let config = try #require(params)
        config.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        config.pointee.codec_id = codec
        config.pointee.sample_rate = 96_000
        av_channel_layout_default(&config.pointee.ch_layout, Int32(channels))
        let decoder = try AudioDecoder(codecParameters: config, timeBase: AVRational(num: 1, den: 96_000))
        let input = try #require(packet)
        try #require(av_new_packet(input, Int32(bytes.count)) >= 0)
        input.pointee.data.update(from: bytes, count: bytes.count)
        input.pointee.pts = 0
        let blocks = try decoder.decode(input) + decoder.finish()
        return try #require(blocks.first)
    }
}
