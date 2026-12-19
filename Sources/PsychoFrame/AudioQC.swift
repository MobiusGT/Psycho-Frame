import Accelerate
import Foundation

/// Channel inspection thresholds, independent of the loudness gates.
public struct AudioQCConfiguration: Sendable {
    /// Samples at or below this magnitude in dBFS count as silence.
    public var silenceThresholdDBFS: Double
    /// Shortest reported continuous silent interval in seconds.
    public var minimumSilenceDuration: Double
    /// Samples at or above this magnitude in dBFS count as clipped.
    public var clippingThresholdDBFS: Double
    /// Interpolated magnitudes strictly above this ceiling in dBTP count as overs.
    public var truePeakCeilingDBTP: Double

    /// Sets independent silence, clipping and true-peak criteria.
    public init(silenceThresholdDBFS: Double = -60, minimumSilenceDuration: Double = 0.5,
                clippingThresholdDBFS: Double = 0, truePeakCeilingDBTP: Double = 0) {
        self.silenceThresholdDBFS = silenceThresholdDBFS
        self.minimumSilenceDuration = minimumSilenceDuration
        self.clippingThresholdDBFS = clippingThresholdDBFS
        self.truePeakCeilingDBTP = truePeakCeilingDBTP
    }
}

/// One contiguous silent interval on the presentation timeline.
public struct AudioSilenceSpan: Sendable, Equatable {
    /// Time of the first silent sample in seconds.
    public let startSeconds: Double
    /// Exclusive end time in seconds.
    public let endSeconds: Double
}

/// Statistics for a single ordered speaker channel.
public struct AudioChannelInspection: Sendable {
    /// FFmpeg speaker abbreviation, with a question mark for inferred multichannel mappings.
    public let speaker: String
    /// Linear power averaged over all frames and converted to dBFS.
    public let rmsDBFS: Double
    /// Highest sample magnitude in dBFS.
    public let samplePeakDBFS: Double
    /// Highest sample or four-phase interpolated magnitude in dBTP.
    public let truePeakDBTP: Double
    /// Number of individual samples meeting the clipping threshold.
    public let clippingCount: Int
    /// Number of interpolated sample positions exceeding the true-peak ceiling.
    public let truePeakOverCount: Int
    /// Qualifying silent runs, including trailing silence.
    public let silenceSpans: [AudioSilenceSpan]
}

/// EBU R128 programme measurements. Unavailable absolute levels are negative infinity.
public struct AudioLoudness: Sendable {
    /// Integrated loudness after absolute and relative gating.
    public let integratedLUFS: Double
    /// Maximum complete 400 ms block.
    public let maxMomentaryLUFS: Double
    /// Maximum complete three-second block.
    public let maxShortTermLUFS: Double
    /// Gated 95th minus 10th percentile, in loudness units.
    public let loudnessRangeLU: Double
    /// True for programmes shorter than one minute or fewer than two retained blocks.
    public let isLRAUnstable: Bool
}

/// Loudness and channel measurements from one pass over PCM.
public struct AudioInspection: Sendable {
    /// K-weighted programme measurements.
    public let loudness: AudioLoudness
    /// Individual results in input order, including LFE.
    public let channels: [AudioChannelInspection]
    /// Left RMS minus right RMS in dB, absent without a pair or for two silent channels.
    public let leftRightImbalanceDB: Double?
    /// Inferred, duplicated or unrecognized speaker assignments.
    public let layoutDiagnostics: [String]
}

extension PsychoFrameTools {
    /// Measures the selected track using unclipped native channels at the requested rate.
    /// Layout and scalar format overrides on the extraction request are ignored for QC.
    public static func inspectAudio(_ request: PCMExtractionRequest,
                                    configuration: AudioQCConfiguration = .init()) async throws -> AudioInspection {
        let native = PCMExtractionRequest(source: request.source, audioTrackIndex: request.audioTrackIndex,
                                          timeRange: request.timeRange, targetSampleRate: request.targetSampleRate,
                                          chunkFrameCount: request.chunkFrameCount)
        var meter: AudioQCAccumulator?
        for try await chunk in streamPCM(native) {
            try Task.checkCancellation()
            if meter == nil {
                meter = try AudioQCAccumulator(sampleRate: chunk.sampleRate, channelLayout: chunk.timingProvenance.channelLayout,
                                               startSeconds: chunk.startTime.cmTime.seconds, configuration: configuration)
            }
            try meter?.append(chunk.samples.floats)
        }
        try Task.checkCancellation()
        guard let meter else { throw TimelineError.invalidArgument }
        return meter.result()
    }

    /// Inspects an already extracted buffer in its delivered channel order.
    public static func inspectAudio(_ buffer: PCMBuffer,
                                    configuration: AudioQCConfiguration = .init()) throws -> AudioInspection {
        var meter = try AudioQCAccumulator(sampleRate: buffer.sampleRate, channelLayout: buffer.timingProvenance.channelLayout,
                                           startSeconds: buffer.actualStartSeconds, configuration: configuration)
        try meter.append(buffer.samples.floats)
        return meter.result()
    }
}

/// Streaming R128 and channel meter. Append interleaved float frames in timeline order.
public struct AudioQCAccumulator: Sendable {
    private var states: [ChannelState]
    private var windows: LoudnessWindows
    private let origin: Double
    private let rate: Int
    private let diagnostics: [String]

    /// Creates a meter using ordered speaker labels such as FL, FR, FC, LFE, SL and SR.
    /// Unknown labels receive unit gain and a diagnostic.
    public init(sampleRate: Int, channelLayout: [String], startSeconds: Double = 0,
                configuration: AudioQCConfiguration = .init()) throws {
        guard (8000...768_000).contains(sampleRate), !channelLayout.isEmpty, startSeconds.isFinite,
              configuration.minimumSilenceDuration >= 0, configuration.minimumSilenceDuration.isFinite,
              configuration.silenceThresholdDBFS.isFinite, configuration.clippingThresholdDBFS.isFinite,
              configuration.truePeakCeilingDBTP.isFinite else { throw TimelineError.invalidArgument }
        origin = startSeconds
        rate = sampleRate
        windows = LoudnessWindows(rate: sampleRate)
        states = channelLayout.map { ChannelState(label: $0, rate: sampleRate, settings: configuration) }
        var seen: Set<String> = []
        var issues: [String] = []
        for state in states {
            if state.label.contains("?") { issues.append("Inferred channel \(state.label)") }
            if !seen.insert(state.name).inserted { issues.append("Duplicate channel \(state.name)") }
            if state.weight == nil { issues.append("Unknown channel \(state.label), using unit weight") }
        }
        diagnostics = issues
    }

    /// Consumes complete frames, retaining filter history across calls. Discard the meter on cancellation.
    public mutating func append(_ samples: [Float]) throws {
        let count = states.count
        guard samples.count.isMultiple(of: count) else { throw TimelineError.invalidArgument }
        for start in stride(from: 0, to: samples.count, by: count * 4096) {
            try Task.checkCancellation()
            let size = min(4096, (samples.count - start) / count)
            var energy = [Double](repeating: 0, count: size)
            for channel in states.indices {
                let values = (0..<size).map { samples[start + $0 * count + channel] }
                try states[channel].consume(values, offset: windows.frames, energy: &energy)
            }
            windows.consume(energy)
        }
    }

    /// Returns a snapshot, draining the interpolation tail without modifying the running meter.
    public func result() -> AudioInspection {
        let channels = states.map { $0.result(frames: windows.frames, rate: rate, origin: origin) }
        var difference: Double?
        if let left = states.firstIndex(where: { $0.name == "FL" }),
           let right = states.firstIndex(where: { $0.name == "FR" }) {
            let delta = channels[left].rmsDBFS - channels[right].rmsDBFS
            if !delta.isNaN { difference = delta }
        }
        return AudioInspection(loudness: windows.result(), channels: channels, leftRightImbalanceDB: difference,
                               layoutDiagnostics: diagnostics)
    }
}

private struct Biquad: Sendable {
    let b0, b1, b2, a1, a2: Double
    var z1 = 0.0
    var z2 = 0.0

    // Bilinear transform of the Annex 1 reference sections. The RLB
    // numerator deliberately remains [1, -2, 1] at every rate.
    init(rate: Int, shelf: Bool) {
        let frequency = shelf ? 1681.974450955533 : 38.13547087602444
        let quality = shelf ? 0.7071752369554196 : 0.5003270373238773
        let k = tan(.pi * frequency / Double(rate))
        let square = k * k
        let norm = 1 + k / quality + square
        let high = pow(10.0, 3.999843853973347 / 20)
        let middle = pow(high, 0.4996667741545416) * k / quality
        b0 = shelf ? (high + middle + square) / norm : 1
        b1 = shelf ? 2 * (square - high) / norm : -2
        b2 = shelf ? (high - middle + square) / norm : 1
        a1 = 2 * (square - 1) / norm
        a2 = (1 - k / quality + square) / norm
    }

    mutating func filter(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

private struct TruePeak: Sendable {
    // BS.1770 Annex 2, exact binary fractions. The remaining phases mirror these two.
    static let phases: [[Float]] = {
        let first: [Float] = [14, 90, -161, 272, -487, 1125, 7964, -838, 390, -218, 122, -68]
        let second: [Float] = [-239, 240, -424, 730, -1364, 3810, 6388, -1641, 832, -477, 271, -155]
        return [first, second, Array(second.reversed()), Array(first.reversed())].map { $0.map { $0 / 8192 } }
    }()

    var history = [Float](repeating: 0, count: 11)
    var peak: Float = 0
    var overs = 0

    mutating func consume(_ values: [Float], ceiling: Float) {
        let signal = history + values
        var output = [Float](repeating: 0, count: values.count)
        for phase in Self.phases {
            vDSP_conv(signal, 1, phase, 1, &output, 1, vDSP_Length(values.count), 12)
            peak = max(peak, vDSP.maximumMagnitude(output))
            for value in output where abs(value) > ceiling { overs += 1 }
        }
        history = Array(signal.suffix(11))
    }
}

private struct ChannelState: Sendable {
    let label: String
    let name: String
    let weight: Double?
    let silence: Float
    let minimum: Double
    let clipping: Float
    let ceiling: Float
    var shelf: Biquad
    var highPass: Biquad
    var interpolation = TruePeak()
    var squares = 0.0
    var peak: Float = 0
    var clips = 0
    var silentStart: Int?
    var runs: [Range<Int>] = []

    init(label: String, rate: Int, settings: AudioQCConfiguration) {
        self.label = label
        let speaker = label.uppercased().replacingOccurrences(of: "?", with: "")
        switch speaker {
        case "L": name = "FL"
        case "R": name = "FR"
        case "C", "MONO": name = "FC"
        default: name = speaker
        }
        switch name {
        case "LFE", "LFE2": weight = 0
        case "SL", "SR", "LS", "RS", "BL", "BR": weight = 1.41
        case "FL", "FR", "FC", "BC", "FLC", "FRC", "TC", "TFL", "TFR", "TFC", "TBL", "TBR", "TBC": weight = 1
        default: weight = nil
        }
        silence = Float(pow(10, settings.silenceThresholdDBFS / 20))
        minimum = settings.minimumSilenceDuration * Double(rate)
        clipping = Float(pow(10, settings.clippingThresholdDBFS / 20))
        ceiling = Float(pow(10, settings.truePeakCeilingDBTP / 20))
        shelf = Biquad(rate: rate, shelf: true)
        highPass = Biquad(rate: rate, shelf: false)
    }

    mutating func consume(_ values: [Float], offset: Int, energy: inout [Double]) throws {
        for (index, value) in values.enumerated() {
            guard value.isFinite else { throw TimelineError.invalidArgument }
            let magnitude = abs(value)
            if magnitude >= clipping { clips += 1 }
            if magnitude <= silence {
                if silentStart == nil { silentStart = offset + index }
            } else if let start = silentStart {
                if Double(offset + index - start) >= minimum { runs.append(start..<(offset + index)) }
                silentStart = nil
            }
            peak = max(peak, magnitude)
            let input = Double(value)
            squares += input * input
            let filtered = highPass.filter(shelf.filter(input))
            energy[index] += filtered * filtered * (weight ?? 1)
        }
        interpolation.consume(values, ceiling: ceiling)
    }

    func result(frames: Int, rate: Int, origin: Double) -> AudioChannelInspection {
        var final = interpolation
        final.consume(Array(repeating: 0, count: 11), ceiling: ceiling)
        var spans = runs
        if let start = silentStart, Double(frames - start) >= minimum { spans.append(start..<frames) }
        return AudioChannelInspection(
            speaker: label, rmsDBFS: 10 * log10(squares / Double(max(1, frames))),
            samplePeakDBFS: 20 * log10(Double(peak)), truePeakDBTP: 20 * log10(Double(max(peak, final.peak))),
            clippingCount: clips, truePeakOverCount: final.overs, silenceSpans: spans.map {
                AudioSilenceSpan(startSeconds: origin + Double($0.lowerBound) / Double(rate),
                                 endSeconds: origin + Double($0.upperBound) / Double(rate))
            }
        )
    }
}

private struct LoudnessWindows: Sendable {
    let rate: Int
    var frames = 0
    var partial = 0.0
    var hops: [(power: Double, frames: Int)] = []
    var momentary: [Double] = []
    var shortTerm: [Double] = []

    mutating func consume(_ values: [Double]) {
        for energy in values {
            partial += energy
            frames += 1
            let boundary = frames * 10 / rate
            guard boundary > (frames - 1) * 10 / rate else { continue }
            let previous = ((boundary - 1) * rate + 9) / 10
            hops.append((partial, frames - previous))
            partial = 0
            if hops.count > 30 { hops.removeFirst() }
            if hops.count >= 4 { momentary.append(meanPower(4)) }
            if hops.count == 30 { shortTerm.append(meanPower(30)) }
        }
    }

    private func meanPower(_ count: Int) -> Double {
        let blocks = hops.suffix(count)
        return blocks.reduce(0) { $0 + $1.power } / Double(blocks.reduce(0) { $0 + $1.frames })
    }

    private func level(_ energy: Double) -> Double { -0.691 + 10 * log10(energy) }

    private func gated(_ values: [Double], factor: Double) -> [Double] {
        let absolute = values.filter { level($0) >= -70 }
        let threshold = absolute.reduce(0, +) * factor / Double(max(1, absolute.count))
        return absolute.filter { $0 >= threshold }
    }

    func result() -> AudioLoudness {
        let integrated = gated(momentary, factor: 0.1)
        let retained = gated(shortTerm, factor: 0.01).sorted()
        func percentile(_ fraction: Double) -> Double {
            level(retained[Int((Double(retained.count - 1) * fraction).rounded())])
        }
        return AudioLoudness(
            integratedLUFS: level(integrated.reduce(0, +) / Double(max(1, integrated.count))),
            maxMomentaryLUFS: level(momentary.max() ?? 0), maxShortTermLUFS: level(shortTerm.max() ?? 0),
            loudnessRangeLU: retained.isEmpty ? 0 : percentile(0.95) - percentile(0.10),
            isLRAUnstable: frames < rate * 60 || retained.count < 2
        )
    }
}
