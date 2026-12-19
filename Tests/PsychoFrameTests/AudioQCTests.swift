import Foundation
import Testing
@testable import PsychoFrame

struct AudioQCTests {
    @Test(arguments: [44_100, 48_000, 96_000])
    func referenceSine(rate: Int) throws {
        let signal = sine(rate: rate)
        var mono = try AudioQCAccumulator(sampleRate: rate, channelLayout: ["FC"])
        var stereo = try AudioQCAccumulator(sampleRate: rate, channelLayout: ["FL", "FR"])
        let pair = signal.flatMap { [$0, $0] }
        for _ in 0..<3 {
            try mono.append(signal)
            try stereo.append(pair)
        }
        let one = mono.result()
        let two = stereo.result()
        #expect(abs(one.channels[0].rmsDBFS + 3.0103) < 0.001)
        #expect(abs(one.loudness.integratedLUFS + 3.01) < 0.1)
        #expect(abs(two.loudness.integratedLUFS) < 0.1)
        #expect(abs(two.loudness.maxShortTermLUFS) < 0.1)
        #expect(abs(two.loudness.maxMomentaryLUFS) < 0.1)
        #expect(two.loudness.isLRAUnstable)
        #expect(two.layoutDiagnostics.isEmpty)
    }

    @Test func speakerWeights() throws {
        var meter = try AudioQCAccumulator(sampleRate: 48_000, channelLayout: ["LFE"])
        var surround = try AudioQCAccumulator(sampleRate: 48_000, channelLayout: ["SL"])
        let signal = sine(rate: 48_000)
        try meter.append(signal)
        try surround.append(signal)
        let lfe = meter.result()
        #expect(lfe.loudness.integratedLUFS == -.infinity)
        #expect(lfe.channels[0].truePeakDBTP >= -0.01)
        #expect(abs(surround.result().loudness.integratedLUFS + 3.01 - 10 * log10(1.41)) < 0.1)
    }

    @Test func independentGates() throws {
        var meter = try AudioQCAccumulator(sampleRate: 48_000, channelLayout: ["FC"])
        let signal = sine(rate: 48_000)
        // The -15 dB segment survives the LRA gate alone. The -35 dB segment
        // fails both relative gates and the -80 dB segment fails the absolute gate.
        for level in [0.0, -15, -35, -80] {
            let gain = Float(pow(10, level / 20))
            let segment = signal.map { $0 * gain }
            for _ in 0..<16 { try meter.append(segment) }
        }
        let result = meter.result().loudness
        #expect(abs(result.integratedLUFS + 3.01) < 0.15)
        #expect(abs(result.loudnessRangeLU - 15) < 0.15)
        #expect(!result.isLRAUnstable)
        var quiet = try AudioQCAccumulator(sampleRate: 48_000, channelLayout: ["FC"])
        try quiet.append(signal.map { $0 * 0.0001 })
        #expect(quiet.result().loudness.integratedLUFS == -.infinity)
        #expect(quiet.result().loudness.maxMomentaryLUFS.isFinite)
    }

    @Test func quarterRatePeakAcrossPulls() throws {
        // sqrt(2) * sin(n * pi/2 + pi/4) has sample peaks of 1.
        let samples: [Float] = Array(repeating: [Float(1), 1, -1, -1], count: 1200).flatMap { $0 }
        var meter = try AudioQCAccumulator(sampleRate: 48_000, channelLayout: ["L", "R"])
        let stereo = samples.flatMap { [$0, $0 * 0.8] }
        for start in stride(from: 0, to: stereo.count, by: 26) {
            try meter.append(Array(stereo[start..<min(stereo.count, start + 26)]))
        }
        let result = meter.result()
        let left = result.channels[0]
        let right = result.channels[1]
        #expect(abs(left.truePeakDBTP - 3.01) < 0.1)
        #expect(left.clippingCount == samples.count)
        #expect(left.samplePeakDBFS == 0)
        #expect(right.clippingCount == 0)
        #expect(right.truePeakOverCount > 0)
        #expect(right.truePeakDBTP > 0)
        #expect(right.samplePeakDBFS < 0)
        #expect(meter.result().channels[0].truePeakOverCount == left.truePeakOverCount)
    }

    @Test func silenceAndBalance() throws {
        let settings = AudioQCConfiguration(silenceThresholdDBFS: -40, minimumSilenceDuration: 0.1,
                                            clippingThresholdDBFS: -6.1, truePeakCeilingDBTP: 1)
        var meter = try AudioQCAccumulator(sampleRate: 48_000, channelLayout: ["FR", "FL", "X?"],
                                           startSeconds: 2, configuration: settings)
        let silence = [Float](repeating: 0, count: 3 * 6000)
        try meter.append(silence)
        try meter.append(silence)
        try meter.append(Array(repeating: [Float(0.25), 0.5, 0.005], count: 12_000).flatMap { $0 })
        try meter.append(silence)
        let result = meter.result()
        let imbalance = try #require(result.leftRightImbalanceDB)
        #expect(abs(imbalance - 6.0206) < 0.001)
        #expect(result.channels[1].clippingCount == 12_000)
        #expect(result.channels[0].clippingCount == 0)
        #expect(result.channels[1].truePeakOverCount == 0)
        let runs = result.channels[0].silenceSpans
        try #require(runs.count == 2)
        #expect(runs[0].startSeconds == 2)
        #expect(runs[0].endSeconds == 2.25)
        #expect(runs[1].startSeconds == 2.5)
        #expect(runs[1].endSeconds == 2.625)
        #expect(result.channels[2].silenceSpans.count == 1)
        #expect(!result.layoutDiagnostics.isEmpty)
    }

    private func sine(rate: Int) -> [Float] {
        (0..<rate).map { Float(sin(2 * Double.pi * 997 * Double($0) / Double(rate))) }
    }
}
