import CoreMedia
import Foundation
import Synchronization
import Testing
@testable import PsychoFrame
import struct PsychoFrame.AlignmentOptions

struct AlignmentSolverTests {
    private let enabled = PsychoFrameConfiguration(enabledCapabilities: [.autoAlignment])

    private func options(_ count: Int = 1) -> AlignmentOptions {
        AlignmentOptions(configuration: enabled, probeCount: count, probeDurationSeconds: 0.75,
                         maxSearchWindowSeconds: 2, candidateSpeedRatios: [1])
    }

    @Test func disabledBeforeOpening() async throws {
        let missing = MediaSource.file(URL(fileURLWithPath: "/missing-alignment-source"))
        await #expect(throws: AlignmentError.capabilityDisabled(.autoAlignment)) {
            try await PsychoFrameTools.solveAlignment(leader: missing, follower: missing)
        }
        await #expect(throws: AlignmentError.capabilityDisabled(.autoAlignment)) {
            try await PsychoFrameTools.resolveAlignmentSpan(leader: missing, follower: missing,
                leaderRange: time(0)...time(10), anchors: [])
        }
    }

    @Test func thumbnailWindow() async throws {
        let clip = try AlignmentClip(frames: 80)
        defer { clip.remove() }
        let images = try await PsychoFrameTools.extractLumaThumbnails(source: clip.source, around: time(40), frameCount: 7)
        #expect(images.compactMap(\.frameIndex) == Array(37...43))
        for (i, image) in images.enumerated() {
            #expect(image.width == 32 && image.height == 32)
            #expect(image.yBytes == AlignmentClip.pixels(37 + i))
            #expect(image.pts.cmTime == time(37 + i).cmTime)
            #expect(image.identity?.presentationIndex == image.frameIndex)
            #expect(image.identity?.normalizedTimelinePTS == image.pts)
            #expect(image.identity?.decodePath == .offClockSoftware)
        }
    }

    @Test func thumbnailCancellation() async throws {
        let clip = try AlignmentClip(frames: 30)
        defer { clip.remove() }
        let job = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PsychoFrameTools.extractLumaThumbnails(source: clip.source, around: time(10), frameCount: 7)
        }
        await #expect(throws: CancellationError.self) { try await job.value }
    }

    @Test(arguments: [3.75, -12.40])
    func signedFFTOffsets(shift: Double) throws {
        let rate = 12000
        let reference = noise(12000)
        var search = noise(360000, seed: 137)
        let location = Int(((15 + shift) * Double(rate)).rounded())
        search.replaceSubrange(location..<(location + reference.count), with: reference.map { 0.4 * $0 + 0.1 })
        let locks = try AudioLock.search(leader: reference, follower: search, sampleRate: rate,
                                         leaderStart: 15, followerStart: 0, ratios: [1], window: 15)
        let lock = try #require(locks.first)
        #expect(abs(lock.offset - shift) < 1e-9)
        #expect(lock.psr > 50)
        #expect(lock.peak > 0.99)
    }

    @Test func rateBeforeLateSearch() throws {
        let rate = 2400
        let ratio = 1001.0 / 960
        let reference = noise(9601)
        // An independent rational-clock resampler, with integer source positions.
        let stretched: [Float] = (0...10010).map { i in
            let quotient = i * 960 / 1001
            let fraction = Float(i * 960 % 1001) / 1001
            return (1 - fraction) * reference[quotient] + fraction * reference[min(9600, quotient + 1)]
        }
        let late = 1430.0
        #expect(late * (ratio - 1) > 60)
        for origin in [10.0, late] {
            let offset = 1.25
            let location = Int(((origin * ratio + offset) * Double(rate)).rounded())
            var search = [Float](repeating: 0, count: location + stretched.count + 12000)
            search.replaceSubrange(location..<(location + stretched.count), with: stretched)
            let locks = try AudioLock.search(leader: reference, follower: search, sampleRate: rate, leaderStart: origin,
                followerStart: 0, ratios: AlignmentOptions().candidateSpeedRatios, window: 60)
            let lock = try #require(locks.first)
            #expect(abs(lock.ratio - ratio) < 1e-10)
            #expect(abs(lock.offset - offset) < 1e-8)
            #expect(lock.psr > 20)
        }
    }

    @Test func primingAcrossHeldFrames() async throws {
        let audio = noise(120 * 600)
        let leader = try AlignmentClip(frames: 120, audio: audio)
        defer { leader.remove() }
        let follower = try AlignmentClip(frames: 121, audio: [Float](repeating: 0, count: 600) + audio)
        defer { follower.remove() }
        let updates = Mutex<[AlignmentProgress]>([])
        let result = try await PsychoFrameTools.solveAlignment(leader: leader.source, follower: follower.source,
            options: options(3)) { update in updates.withLock { $0.append(update) } }
        let progress = updates.withLock { $0 }
        #expect(progress.last?.fractionCompleted == 1)
        #expect(progress.map(\.fractionCompleted) == progress.map(\.fractionCompleted).sorted())
        #expect(result.diagnostics.count == 3)
        for probe in result.diagnostics {
            #expect(probe.method == .audioAndVisual)
            #expect(abs((probe.audioOffsetSeconds ?? 0) - 0.05) < 1e-6)
            #expect(probe.visualSnapFrameDelta == -1)
            #expect(result.mapLeaderToFollower(pts: probe.leaderProbeTime)?.pts.cmTime == probe.leaderProbeTime.cmTime)
        }
        #expect(try JSONDecoder().decode(TimelineAlignment.self, from: JSONEncoder().encode(result)) == result)
    }

    @Test(arguments: [false, true])
    func visualOnly(uncorrelated: Bool) async throws {
        let leader = try AlignmentClip(frames: 100, audio: uncorrelated ? noise(60000) : [Float](repeating: 0, count: 60000))
        defer { leader.remove() }
        let follower = try AlignmentClip(frames: 110, audio: noise(66000, seed: 319)) { $0 - 10 }
        defer { follower.remove() }
        let result = try await PsychoFrameTools.solveAlignment(leader: leader.source, follower: follower.source, options: options())
        #expect(result.diagnostics.first?.method == .visualFallback)
        #expect(result.mapLeaderToFollower(pts: time(50))?.pts.cmTime == time(60).cmTime)
    }

    @Test func heldPicturesDoNotLock() async throws {
        let clip = try AlignmentClip(frames: 50) { _ in 7 }
        defer { clip.remove() }
        let result = try await PsychoFrameTools.solveAlignment(leader: clip.source, follower: clip.source, options: options())
        #expect(result.diagnostics.first?.method == .unresolved)
        #expect(result.segments.first?.kind == .unmatchedGap)
        #expect(result.mapLeaderToFollower(pts: time(25)) == nil)
    }

    @Test func insertionAndBoundedManualLock() async throws {
        let leader = try AlignmentClip(frames: 160)
        defer { leader.remove() }
        let follower = try AlignmentClip(frames: 194) { frame in
            if frame < 90 { return frame - 10 }
            if frame < 114 { return frame + 600 }
            return frame - 34
        }
        defer { follower.remove() }
        let result = try await PsychoFrameTools.solveAlignment(leader: leader.source, follower: follower.source,
                                                               options: options(4))
        #expect(result.hasMidFileCuts)
        #expect(result.segments.map(\.kind) == [.matched, .matched])
        #expect(result.mapLeaderToFollower(pts: time(40))?.pts.cmTime == time(50).cmTime)
        #expect(result.mapLeaderToFollower(pts: time(120))?.pts.cmTime == time(154).cmTime)
        let anchor = AlignmentAnchor(leaderPTS: time(40), leaderFrameIndex: 40,
                                     followerPTS: time(56), followerFrameIndex: 56)
        let revised = try await PsychoFrameTools.resolveAlignmentSpan(leader: leader.source, follower: follower.source,
            leaderRange: time(20)...time(60), anchors: [anchor], options: options())
        #expect(revised.diagnostics.first?.method == .manualAnchor)
        #expect(revised.mapLeaderToFollower(pts: time(40))?.pts.cmTime == time(56).cmTime)
        #expect(revised.mapLeaderToFollower(pts: time(80))?.pts.cmTime == time(80).cmTime)
        #expect(revised.segments.first?.leaderStartPTS.cmTime == time(20).cmTime)
        #expect(revised.segments.last?.leaderEndPTS.cmTime == time(60).cmTime)
        let ranked = revised.alternativeCandidates
        #expect(ranked.first?.offsetSeconds == 0.5)
        #expect(ranked.map(\.confidence) == ranked.map(\.confidence).sorted(by: >))
    }

    @Test func deletionLeavesGap() async throws {
        let leader = try AlignmentClip(frames: 200)
        defer { leader.remove() }
        let follower = try AlignmentClip(frames: 180) { $0 < 90 ? $0 : $0 + 20 }
        defer { follower.remove() }
        let result = try await PsychoFrameTools.solveAlignment(leader: leader.source, follower: follower.source,
                                                               options: options(4))
        #expect(result.hasMidFileCuts)
        #expect(result.segments.map(\.kind) == [.matched, .unmatchedGap, .matched])
        #expect(result.mapLeaderToFollower(pts: time(100)) == nil)
        #expect(result.mapLeaderToFollower(pts: time(150))?.pts.cmTime == time(130).cmTime)
    }

    @Test func legacyArchive() throws {
        let original = TimelineAlignment(globalFrameOffset: 10)
        let data = try JSONEncoder().encode(original)
        #expect(!String(decoding: data, as: UTF8.self).contains("probeEvidence"))
        let decoded = try JSONDecoder().decode(TimelineAlignment.self, from: data)
        #expect(decoded.diagnostics.isEmpty && decoded.alternativeCandidates.isEmpty)
        #expect(decoded.mapLeaderToFollower(pts: time(10), frameIndex: 10)?.frameIndex == 20)
    }
}

private func time(_ frame: Int) -> RationalTime { RationalTime(milliseconds: Double(frame * 50)) }

private func noise(_ count: Int, seed: UInt32 = 17) -> [Float] {
    var state = seed
    return (0..<count).map { _ in
        state = state &* 1664525 &+ 1013904223
        return Float(state >> 8) / 16777216 - 0.5
    }
}

// Minimal 20 fps AVC I_PCM movie with an optional 12 kHz signed PCM track.
// Every group of four frames holds one cel, including the probe centers.
private struct AlignmentClip {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
    var source: MediaSource { .file(url) }
    func remove() { try? FileManager.default.removeItem(at: url) }

    static func pixels(_ frame: Int) -> [UInt8] {
        let seed = UInt32(truncatingIfNeeded: frame >= 0 ? frame / 4 : 900 - frame)
        let cells = noise(64, seed: seed &* 19731).map { UInt8(126 + $0 * 200) }
        return (0..<1024).map { cells[$0 / 128 * 8 + $0 % 32 / 4] }
    }

    init(frames: Int, audio: [Float] = [], picture: (Int) -> Int = { $0 }) throws {
        let header = atom("ftyp", Array("isom".utf8) + words(0) + Array("isomavc1".utf8))
        var samples = [UInt8]()
        var sizes = [Int]()
        for i in 0..<frames {
            let slice = Self.slice(Self.pixels(picture(i)))
            let sample = words(slice.count) + slice
            sizes.append(sample.count)
            samples += sample
        }
        let duration = 600 * frames
        let offset = header.count + 8
        let identity = words(65536, 0, 0, 0, 65536, 0, 0, 0, 1073741824)
        var movie = words(0, 0, 0, 12000, duration, 65536, 16777216, 0, 0)
        movie += identity + words(0, 0, 0, 0, 0, 0, 3)
        var metadata = atom("mvhd", movie)
        func track(_ video: Bool, _ position: Int, _ description: [UInt8]) -> [UInt8] {
            let count = video ? frames : audio.count
            let side = video ? 32 << 16 : 0
            var track = words(7, 0, 0, video ? 1 : 2, 0, duration, 0, 0, 0, video ? 0 : 16777216)
            track += identity + words(side, side)
            let media = atom("mdhd", words(0, 0, 0, 12000, duration, 0x55C40000))
            let kind = Array((video ? "vide" : "soun").utf8)
            let handler = atom("hdlr", words(0, 0) + kind + words(0, 0, 0) + [0])
            let info = video ? atom("vmhd", words(1, 0, 0)) : atom("smhd", words(0, 0))
            let data = atom("dinf", atom("dref", words(0, 1) + atom("url ", words(1))))
            var table = atom("stsd", words(0, 1) + description)
            table += atom("stts", words(0, 1, count, video ? 600 : 1))
            table += atom("stsc", words(0, 1, 1, count, 1))
            table += atom("stsz", words(0, video ? 0 : 2, count) + (video ? sizes.flatMap { words($0) } : []))
            table += atom("stco", words(0, 1, position))
            let contents = media + handler + atom("minf", info + data + atom("stbl", table))
            return atom("trak", atom("tkhd", track) + atom("mdia", contents))
        }
        metadata += track(true, offset, Self.avc())
        if !audio.isEmpty {
            metadata += track(false, offset + samples.count, atom("sowt", words(0, 1, 0, 0, 0x10010, 0, 12000 << 16)))
            for sample in audio {
                let word = UInt16(bitPattern: Int16(sample * 32000))
                samples += [UInt8(truncatingIfNeeded: word), UInt8(word >> 8)]
            }
        }
        try Data(header + atom("mdat", samples) + atom("moov", metadata)).write(to: url)
    }

    private static func avc() -> [UInt8] {
        var sps = Bits()
        for value in [0, 0, 2, 1] { sps.unsigned(value) }
        sps.bits(0, 1)
        sps.unsigned(1)
        sps.unsigned(1)
        sps.bits(12, 4)
        let sequence = [UInt8(0x67), 66, 0, 30] + sps.finish()
        var pps = Bits()
        pps.bits(0b1100111000111000, 16)
        let parameters = [UInt8(0x68)] + pps.finish()
        var config: [UInt8] = [1, 66, 0, 30, 255, 225, 0, UInt8(sequence.count)]
        config += sequence + [1, 0, UInt8(parameters.count)] + parameters
        var video = words(0, 1, 0, 0, 0, 0, 0x200020, 0x480000, 0x480000, 0)
        video += [0, 1] + [UInt8](repeating: 0, count: 32) + words(0x18FFFF)
        return atom("avc1", video + atom("avcC", config))
    }

    private static func slice(_ pixels: [UInt8]) -> [UInt8] {
        var data = Bits()
        data.unsigned(0)
        data.unsigned(2)
        data.unsigned(0)
        data.bits(0, 4)
        data.unsigned(0)
        data.bits(0, 2)
        data.unsigned(0)
        for block in 0..<4 {
            data.unsigned(25)
            data.align()
            for row in 0..<16 {
                let first = ((block / 2) * 16 + row) * 32 + (block % 2) * 16
                data.bytes += pixels[first..<(first + 16)]
            }
            data.bytes += [UInt8](repeating: 128, count: 128)
        }
        return [0x65] + data.finish()
    }
}

private struct Bits {
    var bytes: [UInt8] = []
    var used = 0

    mutating func bits(_ value: Int, _ count: Int) {
        for index in (0..<count).reversed() {
            if used == 0 { bytes.append(0) }
            bytes[bytes.count - 1] |= UInt8((value >> index) & 1) << (7 - used)
            used = (used + 1) % 8
        }
    }

    mutating func unsigned(_ value: Int) {
        let width = Int.bitWidth - (value + 1).leadingZeroBitCount
        bits(value + 1, width * 2 - 1)
    }

    mutating func align() { used = 0 }

    mutating func finish() -> [UInt8] {
        bits(1, 1)
        return bytes
    }
}

private func words(_ values: Int...) -> [UInt8] {
    values.flatMap { value in [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) } }
}

private func atom(_ name: String, _ bytes: [UInt8]) -> [UInt8] {
    words(bytes.count + 8) + Array(name.utf8) + bytes
}
