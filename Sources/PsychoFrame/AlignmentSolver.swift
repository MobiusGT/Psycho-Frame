import Accelerate
import CoreMedia
import Foundation
import ReelCore

/// Failures specific to automated timeline comparison.
public enum AlignmentError: Error, Sendable, Equatable {
    /// The host has not enabled the required capability.
    case capabilityDisabled(PsychoFrameCapability)
    /// Accelerate could not allocate a transform for the requested probe.
    case transformUnavailable
}

// A linear (zero-padded) correlation. The leader template is stretched to the
// hypothesis's follower clock before measuring any lag.
struct AudioLock {
    let offset: Double
    let ratio: Double
    let psr: Double
    let peak: Double
    var confidence: Double { peak * min(1, psr / 12) }

    static func search(leader: [Float], follower: [Float], sampleRate: Int, leaderStart: Double,
                       followerStart: Double, ratios: [Double], window: Double) throws -> [AudioLock] {
        guard leader.count >= 32, follower.count >= 32 else { return [] }
        let rate = Double(sampleRate)
        var locks: [AudioLock] = []
        for ratio in ratios {
            try Task.checkCancellation()
            let count = Int((Double(leader.count - 1) * ratio).rounded(.down)) + 1
            guard count >= 32, count <= follower.count else { continue }
            let predicted = leaderStart * ratio - followerStart
            let lower = max(0, Int(((predicted - window) * rate).rounded()))
            let upper = min(follower.count - count, Int(((predicted + window) * rate).rounded()))
            guard upper >= lower else { continue }
            var template = leader
            if ratio != 1 {
                template = (0..<count).map { sample in
                    let position = Double(sample) / ratio
                    let i = min(leader.count - 2, Int(position))
                    return leader[i] + Float(position - Double(i)) * (leader[i + 1] - leader[i])
                }
            }
            let mean = vDSP.mean(template)
            vDSP.add(-mean, template, result: &template)
            let power = Double(vDSP.sumOfSquares(template))
            guard power > Double(count) * 1e-10 else { continue }
            let region = Array(follower[lower..<(upper + count)])
            let dots = try correlate(template, region)
            var sum = 0.0
            var squares = 0.0
            var scores = [Double](repeating: 0, count: upper - lower + 1)
            for i in region.indices {
                if i & 16383 == 0 { try Task.checkCancellation() }
                let sample = Double(region[i])
                sum += sample
                squares += sample * sample
                if i >= count {
                    let old = Double(region[i - count])
                    sum -= old
                    squares -= old * old
                }
                guard i >= count - 1 else { continue }
                let variance = squares - sum * sum / Double(count)
                let lag = i + 1 - count
                if variance > Double(count) * 1e-10 {
                    scores[lag] = min(1, max(-1, Double(dots[lag]) / sqrt(power * variance)))
                }
            }
            guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best] > 0 else { continue }
            // Exclude the main lobe and its immediate neighbours from the noise floor.
            let guardBand = min(sampleRate / 100, scores.count / 8)
            var sideSum = 0.0
            var sideSquares = 0.0
            var n = 0.0
            for i in scores.indices where abs(i - best) > guardBand {
                sideSum += scores[i]
                sideSquares += scores[i] * scores[i]
                n += 1
            }
            let average = sideSum / max(1, n)
            let sigma = sqrt(max(1e-12, sideSquares / max(1, n) - average * average))
            let psr = n > 1 ? (scores[best] - average) / sigma : 0
            let offset = followerStart + Double(lower + best) / rate - leaderStart * ratio
            locks.append(.init(offset: offset, ratio: ratio, psr: psr, peak: scores[best]))
        }
        return locks.sorted { $0.confidence > $1.confidence }
    }

    private static func correlate(_ a: [Float], _ b: [Float]) throws -> [Float] {
        let exponent = vDSP_Length(Int.bitWidth - (a.count + b.count - 2).leadingZeroBitCount)
        let length = 1 << exponent
        guard let setup = vDSP_create_fftsetup(exponent, FFTRadix(kFFTRadix2)) else {
            throw AlignmentError.transformUnavailable
        }
        defer { vDSP_destroy_fftsetup(setup) }
        var storage = [Float](repeating: 0, count: 4 * length)
        storage.replaceSubrange(0..<a.count, with: a)
        storage.replaceSubrange(length * 2..<(length * 2 + b.count), with: b)
        return storage.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return [] }
            var first = DSPSplitComplex(realp: base, imagp: base + length)
            var second = DSPSplitComplex(realp: base + 2 * length, imagp: base + 3 * length)
            vDSP_fft_zip(setup, &first, 1, exponent, FFTDirection(kFFTDirection_Forward))
            vDSP_fft_zip(setup, &second, 1, exponent, FFTDirection(kFFTDirection_Forward))
            var product = first
            vDSP_zvmul(&first, 1, &second, 1, &product, 1, vDSP_Length(length), -1)
            vDSP_fft_zip(setup, &product, 1, exponent, FFTDirection(kFFTDirection_Inverse))
            var scale = 1 / Float(length)
            let count = b.count - a.count + 1
            vDSP_vsmul(base, 1, &scale, base, 1, vDSP_Length(count))
            return Array(buffer.prefix(count))
        }
    }
}

private struct VisualFingerprint {
    let difference: UInt64
    let perceptual: UInt64
    let luma: [Float]

    init(_ image: LumaThumbnail, dct: vDSP.DCT) {
        let size = image.width
        func pixel(_ x: Int, _ y: Int) -> Float {
            Float(image.yBytes[(y * size / 32) * size + x * size / 32])
        }
        var rows = [Float](repeating: 0, count: 256)
        var hash: UInt64 = 0
        var grid = [Float]()
        for y in 0..<32 {
            let row = (0..<32).map { pixel($0, y) }
            let transformed = dct.transform(row)
            for x in 0..<8 { rows[x * 32 + y] = transformed[x] }
            if y % 4 == 2 {
                for x in 0..<8 {
                    hash = hash << 1 | (row[x * 31 / 8] > row[(x + 1) * 31 / 8] ? 1 : 0)
                    grid.append(row[4 * x + 2])
                }
            }
        }
        var coefficients = [Float]()
        for x in 0..<8 {
            let column = Array(rows[(32 * x)..<(32 * x + 32)])
            coefficients.append(contentsOf: dct.transform(column).prefix(8))
        }
        let median = coefficients.dropFirst().sorted()[31]
        perceptual = coefficients.reduce(UInt64(0)) { ($0 << 1) | ($1 > median ? 1 : 0) }
        difference = hash
        luma = grid
    }

    func distance(_ other: Self) -> Double {
        let bits = (difference ^ other.difference).nonzeroBitCount + (perceptual ^ other.perceptual).nonzeroBitCount
        let delta = vDSP.subtract(luma, other.luma)
        let rms = vDSP.rootMeanSquare(delta)
        return Double(bits) / 192 + Double(rms) / 765
    }

    func change(_ previous: Self) -> Double {
        let rms = vDSP.rootMeanSquare(vDSP.subtract(luma, previous.luma))
        // Quantization noise on a held cel must not become a strong hash transition.
        return min(1, Double(rms) / 16) * distance(previous)
    }
}

private struct VisualLock {
    let frame: Int
    let ratio: Double
    let score: Double
}

private struct VisualMatcher {
    let leader: [VisualFingerprint]
    let follower: [VisualFingerprint]
    let changes: [Double]
    let motion: Double

    init(_ reference: [LumaThumbnail], _ search: [LumaThumbnail]) throws {
        guard let dct = vDSP.DCT(count: 32, transformType: .II) else { throw AlignmentError.transformUnavailable }
        func fingerprints(_ input: [LumaThumbnail]) throws -> [VisualFingerprint] {
            try input.map { image in
                try Task.checkCancellation()
                return VisualFingerprint(image, dct: dct)
            }
        }
        leader = try fingerprints(reference)
        follower = try fingerprints(search)
        changes = zip(leader.dropFirst(), leader).map { $0.change($1) }
        motion = changes.reduce(0, +)
    }

    func score(start: Int, offsets: [Int]) -> Double? {
        guard motion > 0.025, let first = offsets.first, let last = offsets.last,
              start + first >= 0, start + last < follower.count else { return nil }
        var distance = 0.0
        var overlap = 0.0
        var total = motion
        var previous: VisualFingerprint?
        for i in leader.indices {
            let sample = follower[start + offsets[i]]
            distance += leader[i].distance(sample)
            if let previous {
                let change = sample.change(previous)
                total += change
                overlap += min(change, changes[i - 1])
            }
            previous = sample
        }
        // Temporal overlap is zero when all cuts land on held pictures.
        guard overlap > 0.01 else { return nil }
        return 0.65 * (1 - distance / Double(leader.count)) + 0.35 * (2 * overlap / total)
    }
}

extension PsychoFrameTools {
    /// Solves two normalized video timelines off the playback clock. Enable
    /// `.autoAlignment` in the configuration passed to ``TimelineAlignmentOptions``
    /// (alias for ``AlignmentOptions``).
    @concurrent
    public static func solveAlignment(
        leader: MediaSource, follower: MediaSource, options: AlignmentOptions = .init(),
        progress: (@Sendable (AlignmentProgress) -> Void)? = nil
    ) async throws -> TimelineAlignment {
        try await AlignmentSolver.solve(leader, follower, options, range: nil, anchors: [], progress: progress)
    }

    /// Recomputes only the half-open interval between the supplied endpoints.
    /// Manual locks override automatic matches at their coordinates. Outside the
    /// requested interval the returned mapping is the identity. Enable `.autoAlignment`
    /// via ``TimelineAlignmentOptions`` (alias for ``AlignmentOptions``).
    @concurrent
    public static func resolveAlignmentSpan(
        leader: MediaSource, follower: MediaSource, leaderRange: ClosedRange<RationalTime>,
        anchors: [AlignmentAnchor], options: AlignmentOptions = .init()
    ) async throws -> TimelineAlignment {
        try await AlignmentSolver.solve(leader, follower, options, range: leaderRange, anchors: anchors, progress: nil)
    }
}

private struct Observation {
    let diagnostic: AlignmentProbeDiagnostic
    let destination: RationalTime?
    let confidence: Double
    var time: Double { diagnostic.leaderProbeTime.cmTime.seconds }
    var ratio: Double { diagnostic.speedRatio }
    var offset: Double { (destination?.cmTime.seconds ?? time) - time * ratio }
    var manual: Bool { diagnostic.method == .manualAnchor }
}

private func secondsTime(_ seconds: Double) throws -> RationalTime {
    guard let time = RationalTime(comparisonTime: CMTime(seconds: seconds, preferredTimescale: 1_000_000_000)) else {
        throw TimelineError.invalidArgument
    }
    return time
}

private struct AlignmentSolver {
    let leader: AlignmentVideo
    let follower: AlignmentVideo
    let options: AlignmentOptions
    let start: RationalTime
    let end: RationalTime
    let frames: Range<Int>
    let progress: (@Sendable (AlignmentProgress) -> Void)?

    static func solve(_ source: MediaSource, _ target: MediaSource, _ options: AlignmentOptions,
                      range: ClosedRange<RationalTime>?, anchors: [AlignmentAnchor],
                      progress: (@Sendable (AlignmentProgress) -> Void)?) async throws -> TimelineAlignment {
        guard options.autoAlignmentEnabled else { throw AlignmentError.capabilityDisabled(.autoAlignment) }
        try Task.checkCancellation()
        let span = options.probeDurationSeconds * (options.candidateSpeedRatios.max() ?? 1) + 2 * options.maxSearchWindowSeconds
        guard (1...10000).contains(options.probeCount), options.probeDurationSeconds > 0, options.maxSearchWindowSeconds >= 0,
              (1...768_000).contains(options.audioSampleRate), span * Double(options.audioSampleRate) <= 8_000_000,
              options.minimumAudioConfidence.isFinite, options.minimumAudioConfidence >= 0,
              !options.candidateSpeedRatios.isEmpty, options.candidateSpeedRatios.allSatisfy({ (0.1...10).contains($0) }),
              (0...10000).contains(options.visualSnapRadiusFrames), (8...512).contains(options.visualThumbnailSize),
              options.maxAlternativeCandidates >= 0 else { throw TimelineError.invalidArgument }
        progress?(.init(stage: .indexing, completedProbeCount: 0, totalProbeCount: options.probeCount, fractionCompleted: 0))
        let leader = try await AlignmentVideo(source)
        let start = range?.lowerBound ?? RationalTime(milliseconds: 0)
        let end = try range?.upperBound ?? secondsTime(leader.duration)
        guard start.cmTime.seconds >= 0, end.cmTime.seconds <= leader.duration + 1e-8,
              start.cmTime < end.cmTime else { throw TimelineError.invalidArgument }
        let low = leader.index.match(pts: start, policy: .next)?.frameIndex ?? 0
        let high = leader.index.match(pts: end, policy: .next)?.frameIndex ?? leader.index.count
        guard low < high, leader.index.rationalTime(for: leader.index.entries[low]).cmTime >= start.cmTime else {
            throw FrameExtractionError.outOfRange
        }
        let follower = try await AlignmentVideo(target)
        let solver = Self(leader: leader, follower: follower, options: options, start: start, end: end,
                          frames: low..<high, progress: progress)
        return try await solver.run(anchors)
    }

    private func report(_ stage: AlignmentProgress.Stage, _ count: Int) {
        let fraction = (Double(count) + (stage == .visual ? 0.5 : 0)) / Double(options.probeCount)
        progress?(.init(stage: stage, completedProbeCount: count, totalProbeCount: options.probeCount,
                        fractionCompleted: fraction))
    }

    private func run(_ anchors: [AlignmentAnchor]) async throws -> TimelineAlignment {
        var observations = try anchors.enumerated().map { try manual($1, number: options.probeCount + $0) }
        var alternatives: [AlignmentCandidate] = []
        var preferred: Double?
        for number in 0..<options.probeCount {
            try Task.checkCancellation()
            let fraction = (Double(number) + 0.5) / Double(options.probeCount)
            let frame = frames.lowerBound + Int(Double(frames.count) * fraction)
            let pts = leader.index.rationalTime(for: leader.index.entries[frame])
            report(.audio, number)
            let locks = try await audio(at: pts.cmTime.seconds, preferred: preferred)
            let audio = locks.first { $0.psr >= options.minimumAudioConfidence && $0.peak >= 0.08 }
            if let audio { preferred = audio.ratio }
            report(.visual, number)
            let matches = try await visual(at: frame, audio: audio)
            let best = matches.first
            let unique = matches.dropFirst().first.map { other in
                (best?.score ?? 0) - other.score > 0.005
            } ?? true
            let snap = unique && (best?.score ?? 0) >= (audio == nil ? 0.79 : 0.72) ? best : nil
            let observation = try observation(number, pts, audio, snap)
            let overridden = observations.contains { $0.manual && $0.time == pts.cmTime.seconds }
            if !overridden { observations.append(observation) }
            let limit = min(matches.count, options.maxAlternativeCandidates) + 1
            for match in matches.prefix(limit)
                where match.frame != snap?.frame || overridden {
                let candidate = try self.observation(number, pts, audio, match)
                alternatives.append(.init(offsetSeconds: candidate.offset, speedRatio: candidate.ratio,
                                          confidence: candidate.confidence, diagnostics: [candidate.diagnostic]))
            }
            for lock in locks where lock.ratio != audio?.ratio || overridden || snap != nil {
                let candidate = try self.observation(number, pts, lock, nil)
                if abs(candidate.offset - observation.offset) < 0.0001 && !overridden && lock.ratio == observation.ratio { continue }
                alternatives.append(.init(offsetSeconds: candidate.offset, speedRatio: lock.ratio,
                                          confidence: lock.confidence, diagnostics: [candidate.diagnostic]))
            }
        }
        try Task.checkCancellation()
        observations.sort { $0.time < $1.time }
        let result = try await assemble(observations)
        var ranked: [AlignmentCandidate] = []
        for item in alternatives.sorted(by: { $0.confidence > $1.confidence }) {
            if ranked.count >= options.maxAlternativeCandidates { break }
            if !ranked.contains(where: { $0.speedRatio == item.speedRatio && abs($0.offsetSeconds - item.offsetSeconds) < 0.001 }) {
                ranked.append(item)
            }
        }
        try Task.checkCancellation()
        report(.completed, options.probeCount)
        return result.reporting(observations.map(\.diagnostic), alternatives: ranked)
    }

    private func observation(_ number: Int, _ pts: RationalTime, _ audio: AudioLock?, _ snap: VisualLock?) throws -> Observation {
        let time = pts.cmTime.seconds
        let ratio = audio?.ratio ?? snap?.ratio ?? 1
        let predicted = audio.map { time * ratio + $0.offset }
        let destination: RationalTime?
        let method: AlignmentProbeDiagnostic.Method
        var delta: Int?
        if let snap {
            destination = follower.index.rationalTime(for: follower.index.entries[snap.frame])
            method = audio == nil ? .visualFallback : .audioAndVisual
            if let predicted { delta = snap.frame - follower.frame(at: predicted) }
        } else {
            destination = try predicted.map(secondsTime)
            method = audio == nil ? .unresolved : .audioOnly
        }
        let diagnostic = AlignmentProbeDiagnostic(
            probeIndex: number, leaderProbeTime: pts, audioOffsetSeconds: predicted.map { $0 - time },
            audioConfidence: audio?.psr, speedRatio: ratio, visualSnapFrameDelta: delta,
            visualMatchScore: snap?.score, method: method)
        return Observation(diagnostic: diagnostic, destination: destination, confidence: snap?.score ?? audio?.confidence ?? 0)
    }

    private func manual(_ anchor: AlignmentAnchor, number: Int) throws -> Observation {
        func coordinate(_ video: AlignmentVideo, _ ordinal: Int?, _ pts: RationalTime) throws -> RationalTime {
            guard let ordinal else { return pts }
            guard let item = video.index.entry(atFrameIndex: ordinal) else { throw FrameExtractionError.outOfRange }
            return video.index.rationalTime(for: item)
        }
        let from = try coordinate(leader, anchor.leaderFrameIndex, anchor.leaderPTS)
        let to = try coordinate(follower, anchor.followerFrameIndex, anchor.followerPTS)
        let weight = anchor.lockWeight ?? 1
        guard from.cmTime >= start.cmTime, from.cmTime < end.cmTime, to.cmTime.seconds >= 0,
              to.cmTime.seconds < follower.duration, (0...1).contains(weight) else { throw TimelineError.invalidArgument }
        let diagnostic = AlignmentProbeDiagnostic(probeIndex: number, leaderProbeTime: from, audioOffsetSeconds: nil,
            audioConfidence: nil, speedRatio: 1, visualSnapFrameDelta: nil, visualMatchScore: nil, method: .manualAnchor)
        return Observation(diagnostic: diagnostic, destination: to, confidence: weight)
    }
}

private extension AlignmentVideo {
    func frame(at seconds: Double) -> Int {
        index.snapToNearestFrame(ms: seconds * 1000)?.frameIndex ?? 0
    }

    func time(_ ordinal: Int) -> Double {
        index.rationalTime(for: index.entries[ordinal]).cmTime.seconds
    }
}

private extension AlignmentSolver {
    func audio(at time: Double, preferred: Double?) async throws -> [AudioLock] {
        let duration = min(options.probeDurationSeconds, (end.cmTime.seconds - start.cmTime.seconds) / 2)
        let origin = max(start.cmTime.seconds, min(time - duration / 2, end.cmTime.seconds - duration))
        let rate = options.audioSampleRate
        let window = options.maxSearchWindowSeconds
        do {
            let reference = try await PsychoFrameTools.extractAudioProbe(
                source: leader.source, at: origin, duration: duration, sampleRate: rate, trackIndex: options.leaderAudioTrackIndex)
            guard !reference.samples.isEmpty, vDSP.rootMeanSquare(reference.samples) > 1e-5 else { return [] }
            var remaining = options.candidateSpeedRatios.filter { $0 != preferred }.sorted()
            var locks: [AudioLock] = []
            // Merge overlapping search windows to avoid opening a network file per hypothesis.
            var groups: [[Double]] = preferred.map { [[$0]] } ?? []
            while let first = remaining.first {
                var group = [first]
                remaining.removeFirst()
                while let next = remaining.first, (next - first) * origin <= min(2 * window, 120) {
                    group.append(next)
                    remaining.removeFirst()
                }
                groups.append(group)
            }
            for group in groups {
                try Task.checkCancellation()
                guard let first = group.first, let last = group.last else { continue }
                let lower = max(0, origin * first - window)
                let upper = min(follower.duration, (origin + duration) * last + window)
                guard upper > lower else { continue }
                let search = try await PsychoFrameTools.extractAudioProbe(
                    source: follower.source, at: lower, duration: upper - lower, sampleRate: rate,
                    trackIndex: options.followerAudioTrackIndex)
                let peaks = try AudioLock.search(leader: reference.samples, follower: search.samples, sampleRate: rate,
                    leaderStart: reference.actualStartSeconds, followerStart: search.actualStartSeconds,
                    ratios: group, window: window)
                locks += peaks
                if first == preferred, let best = peaks.first, best.psr >= options.minimumAudioConfidence, best.peak > 0.4 {
                    break
                }
            }
            return locks.sorted { $0.confidence > $1.confidence }
        } catch EngineError.noPlayableStream, TimelineError.invalidTrack {
            try Task.checkCancellation()
            return []
        }
    }
}

private extension AlignmentSolver {
    func visual(at center: Int, audio: AudioLock?) async throws -> [VisualLock] {
        guard audio != nil || options.allowVisualOnlyFallback else { return [] }
        let count = min(25, frames.count)
        let low = min(max(frames.lowerBound, center - count / 2), frames.upperBound - count)
        let size = options.visualThumbnailSize
        let reference = try await leader.thumbnails(low..<(low + count), size: size)
        let time = leader.time(center)
        let ratios = audio.map { [$0.ratio] } ?? options.candidateSpeedRatios
        var matches: [Int: VisualLock] = [:]
        var cached: (range: Range<Int>, matcher: VisualMatcher)?
        for ratio in ratios {
            try Task.checkCancellation()
            let prediction = time * ratio + (audio?.offset ?? 0)
            let base = follower.frame(at: prediction)
            let left: Int
            let right: Int
            if audio != nil {
                left = max(0, base - options.visualSnapRadiusFrames)
                right = min(follower.index.count - 1, base + options.visualSnapRadiusFrames)
            } else {
                left = follower.frame(at: prediction - options.maxSearchWindowSeconds)
                right = follower.frame(at: prediction + options.maxSearchWindowSeconds)
            }
            // Sample the follower on the leader's time grid, including changes of cadence.
            let middle = (left + right) / 2
            let offsets = reference.map { image in
                follower.frame(at: follower.time(middle) + (image.pts.cmTime.seconds - time) * ratio) - middle
            }
            guard let first = offsets.first, let last = offsets.last else { continue }
            let bounds = max(0, left + first)..<min(follower.index.count, right + last + 1)
            if cached?.range.clamped(to: bounds) != bounds {
                let margin = audio == nil ? min(128, bounds.count / 4) : 0
                let range = max(0, bounds.lowerBound - margin)..<min(follower.index.count, bounds.upperBound + margin)
                let pictures = try await follower.thumbnails(range, size: size)
                cached = (range, try VisualMatcher(reference, pictures))
            }
            guard let cached, cached.matcher.motion > 0.025 else { return [] }
            for frame in left...right {
                if frame & 63 == 0 { try Task.checkCancellation() }
                guard let score = cached.matcher.score(start: frame - cached.range.lowerBound, offsets: offsets),
                      score > (matches[frame]?.score ?? 0) else { continue }
                matches[frame] = .init(frame: frame, ratio: ratio, score: score)
            }
        }
        return matches.values.sorted { $0.score == $1.score ? $0.frame < $1.frame : $0.score > $1.score }
    }

    func assemble(_ observations: [Observation]) async throws -> TimelineAlignment {
        var segments: [AlignmentSegment] = []
        var cuts = false
        var lower = start
        var votes: [Double: Double] = [:]
        var confidence = 0.0
        var groups: [[Observation]] = []
        let tolerance = 0.55 * follower.duration / Double(follower.index.count)
        for item in observations {
            confidence += item.confidence
            if item.destination != nil { votes[item.ratio, default: 0] += item.confidence }
            if let previous = groups.last?.last, previous.manual && item.manual && previous.time == item.time {
                throw TimelineError.invalidArgument
            }
            if let previous = groups.last?.last,
               (previous.destination == nil) == (item.destination == nil),
               previous.ratio == item.ratio, abs(previous.offset - item.offset) < tolerance,
               !item.manual && !previous.manual {
                groups[groups.count - 1].append(item)
            } else {
                groups.append([item])
            }
        }
        for i in groups.indices {
            let group = groups[i]
            guard let last = group.last else { continue }
            let representative = group.sorted { $0.offset < $1.offset }[group.count / 2]
            var upper = end
            var nextStart = end
            if i + 1 < groups.count, let next = groups[i + 1].first {
                let midpoint = (last.time + next.time) / 2
                upper = try secondsTime(midpoint)
                nextStart = upper
                if last.destination != nil && next.destination != nil {
                    let jump = (next.ratio - last.ratio) * midpoint + next.offset - last.offset
                    if abs(jump) > tolerance {
                        cuts = true
                        if !last.manual && !next.manual {
                            let missing = max(0, -jump / last.ratio)
                            let boundary = try await cut(after: last, before: next, missing: missing)
                            upper = try secondsTime(boundary)
                            nextStart = try secondsTime(min(next.time, boundary + missing))
                        }
                    }
                }
            }
            if representative.destination == nil {
                segments.append(.init(leaderStartPTS: lower, leaderEndPTS: upper, kind: .unmatchedGap, confidence: 0))
            } else {
                let ratio = representative.ratio
                let delta = representative.destination.map { $0.cmTime - representative.diagnostic.leaderProbeTime.cmTime }
                let destination: RationalTime
                if ratio == 1, let delta, let exact = RationalTime(comparisonTime: lower.cmTime + delta) {
                    destination = exact
                } else {
                    destination = try secondsTime(lower.cmTime.seconds * ratio + representative.offset)
                }
                segments.append(.init(leaderStartPTS: lower, leaderEndPTS: upper, followerStartPTS: destination,
                                      speedRatio: ratio, kind: ratio == 1 ? .matched : .speedAdjusted,
                                      confidence: representative.confidence))
            }
            if upper.cmTime < nextStart.cmTime {
                segments.append(.init(leaderStartPTS: upper, leaderEndPTS: nextStart, kind: .unmatchedGap, confidence: 0))
            }
            lower = nextStart
        }
        return TimelineAlignment(confidence: confidence / Double(observations.count),
                                 detectedDriftRatio: votes.max { $0.value < $1.value }?.key ?? 1,
                                 hasMidFileCuts: cuts, segments: segments)
    }

    // Localize an edit between probes by comparing both predicted sequences.
    // A follower insertion skips follower time. A deletion leaves a leader gap.
    func cut(after left: Observation, before right: Observation, missing: Double) async throws -> Double {
        var low = leader.frame(at: left.time)
        var high = min(frames.upperBound - 1, leader.frame(at: right.time - missing))
        guard low < high else { return (left.time + right.time) / 2 }
        let size = options.visualThumbnailSize
        guard let dct = vDSP.DCT(count: 32, transformType: .II) else { throw AlignmentError.transformUnavailable }
        while high - low > 1 {
            try Task.checkCancellation()
            let mid = (low + high) / 2
            let radius = min(3, mid - low, high - mid)
            let span = (mid - radius)..<(mid + radius + 1)
            let reference = try await leader.thumbnails(span, size: size)
            let signatures = reference.map { VisualFingerprint($0, dct: dct) }
            func cost(_ item: Observation, advance: Double) async throws -> Double {
                let times = reference.map { $0.pts.cmTime.seconds + advance }
                let indices = times.map { follower.frame(at: $0 * item.ratio + item.offset) }
                guard let first = indices.first, let last = indices.last else { return 1 }
                let targets = try await follower.thumbnails(first..<(last + 1), size: size)
                var shifted = signatures
                if advance > 0 {
                    let ordinals = times.map { min(frames.upperBound - 1, leader.frame(at: $0)) }
                    guard let start = ordinals.first, let end = ordinals.last else { return 1 }
                    let pictures = try await leader.thumbnails(start..<(end + 1), size: size)
                    shifted = ordinals.map { VisualFingerprint(pictures[$0 - start], dct: dct) }
                }
                var cost = 0.0
                for i in times.indices {
                    cost += shifted[i].distance(VisualFingerprint(targets[indices[i] - first], dct: dct))
                }
                return cost
            }
            let before = try await cost(left, advance: 0)
            let after = try await cost(right, advance: missing)
            if before == after { return leader.time(mid) }
            if before < after { low = mid } else { high = mid }
        }
        return leader.time(high)
    }
}
