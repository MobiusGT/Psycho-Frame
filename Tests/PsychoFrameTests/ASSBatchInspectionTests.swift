import Foundation
@testable import PsychoFrame
import Testing

enum ASSFixture {
    static let size = VideoSize(width: 320, height: 180)
    static let enabled = PsychoFrameConfiguration(enabledCapabilities: [.assBatchInspection])

    static func script(_ lines: [String], font: String = "Helvetica") -> ASSScriptSource {
        .string("""
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 320
        PlayResY: 180
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,\(font),24,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        \(lines.joined(separator: "\n"))

        """)
    }

    static func line(_ text: String, layer: Int = 0, start: Int = 0, end: Int = 2) -> String {
        "Dialogue: \(layer),0:00:0\(start).00,0:00:0\(end).00,Default,,0,0,0,,\(text)"
    }

    static func box(_ x: Int = 40, _ y: Int = 50, color: String = "FFFFFF", layer: Int = 0) -> String {
        line(#"{\an7\pos(\#(x),\#(y))\1c&H\#(color)&\p1}m 0 0 l 40 0 40 20 0 20 0 0"#, layer: layer)
    }

    static func cancellation<T: Sendable>(_ stream: AsyncThrowingStream<T, Error>) async throws {
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let job = Task {
            defer { signal.finish() }
            var index = 0
            for try await _ in stream {
                index += 1
                if index == 3 { signal.yield(()) }
            }
        }
        for await _ in ready { break }
        // Cancel during the fourth, more expensive render. Swift returns nil if already
        // cancelled on entry to AsyncThrowingStream.Iterator.next().
        try await Task.sleep(for: .milliseconds(2))
        let start = ContinuousClock.now
        job.cancel()
        await #expect(throws: CancellationError.self) { try await job.value }
        #expect(start.duration(to: .now) < .milliseconds(250))
    }

    static let busyLines = Array(repeating: line("Active", start: 1), count: 500)
    static let cancellationTimes = ASSSampleTimes.seconds([0, 0.1, 0.2] + Array(repeating: 1.5, count: 500))
}

struct ASSBatchInspectionTests {
    private func request(_ lines: [String]) -> ASSBatchInspectionRequest {
        .init(script: ASSFixture.script(lines), canvasSize: ASSFixture.size, configuration: ASSFixture.enabled)
    }

    @Test func disabledBeforeFileAccess() async {
        let input = ASSBatchInspectionRequest(script: .file(URL(filePath: "/missing.ass")), canvasSize: ASSFixture.size)
        await #expect(throws: ASSInspectionError.capabilityDisabled(.assBatchInspection)) {
            try await PsychoFrameTools.inspectASSBatch(input)
        }
    }

    @Test(arguments: [true, false])
    func dormantVideo(noSource: Bool) async throws {
        var input = request([ASSFixture.box()])
        input.includeCompositedFrame = noSource
        if !noSource { input.mediaSource = .file(URL(filePath: "/missing.mp4")) }
        let report = try await PsychoFrameTools.inspectASSBatch(input)
        #expect(report.videoStatistics == nil)
        #expect(report.provenance.environment.renderer.contains("libass"))
        #expect(report.provenance.source.fingerprint.count == 64)
        let sample = try #require(report.samples.first)
        #expect(sample.compositedFrame == nil)
        #expect(sample.videoProvenance == nil)
        #expect(sample.time.normalizedPTS == 1_000)
        let event = try #require(sample.events.first)
        #expect(event.composedBounds == CGRect(x: 40, y: 50, width: 40, height: 20))
        #expect(event.visiblePixelCount == 800)
        #expect(event.attributionConfidence == .exact)
    }

    @Test func sameLayerCollision() async throws {
        let line = ASSFixture.line("Two lines")
        let report = try await PsychoFrameTools.inspectASSBatch(request([line, line]))
        let events = try #require(report.samples.first?.events)
        try #require(events.count == 2)
        let first = try #require(events[0].isolatedBounds)
        let second = try #require(events[1].isolatedBounds)
        #expect(first.intersects(second))
        let lower = try #require(events[0].composedBounds)
        let upper = try #require(events[1].composedBounds)
        #expect(!lower.intersects(upper))
        #expect(report.collisionCount == 1)
        #expect(events[0].attributionConfidence == .exact)
        #expect(events[1].attributionConfidence == .composedCollisionAdjusted)
        for event in events {
            #expect(event.visibleContributionBounds == event.composedBounds)
            #expect(event.visiblePixelCount > 0)
            #expect(event.occludedFraction == 0)
        }
    }

    @Test func survivingDialogue() async throws {
        var input = request([ASSFixture.line("First", end: 1), ASSFixture.line("Second")])
        input.times = .seconds([0.5, 1.5])
        let report = try await PsychoFrameTools.inspectASSBatch(input)
        let earlier = try #require(report.samples.first?.events.last)
        let survivor = try #require(report.samples.last?.events.first)
        #expect(earlier.isolatedBounds == survivor.isolatedBounds)
        #expect(survivor.visibleContributionBounds == survivor.composedBounds)
        let adjusted = survivor.composedBounds != survivor.isolatedBounds
        #expect(survivor.attributionConfidence == (adjusted ? .composedCollisionAdjusted : .exact))
    }

    @Test(arguments: [0, 20])
    func occlusion(offset: Int) async throws {
        let input = request([ASSFixture.box(), ASSFixture.box(40 + offset, 50, color: "0000FF", layer: 1)])
        let report = try await PsychoFrameTools.inspectASSBatch(input)
        let lower = try #require(report.samples.first?.events.first)
        #expect(lower.visiblePixelCount == offset * 20)
        #expect(lower.occludedFraction == (offset == 0 ? 1 : 0.5))
        #expect(lower.visibleContributionBounds == (offset == 0 ? nil : CGRect(x: 40, y: 50, width: 20, height: 20)))
        #expect(lower.attributionConfidence == (offset == 0 ? .occluded : .exact))
    }

    @Test func clipping() async throws {
        let report = try await PsychoFrameTools.inspectASSBatch(request([ASSFixture.box(-20, 170)]))
        let event = try #require(report.samples.first?.events.first)
        #expect(event.isClipped)
        #expect(event.clippedEdges == [.left, .bottom])
        #expect(event.visiblePixelCount == 200)
        #expect(report.clippedEventCount == 1)
    }

    @Test func fontEvidence() async throws {
        let name = "NonexistentASSFixtureFace947"
        let source = ASSFixture.script([ASSFixture.line("a\u{301} \u{10FFFD}")], font: name)
        let report = try await PsychoFrameTools.inspectASSBatch(.init(script: source, canvasSize: ASSFixture.size,
                                                                      configuration: ASSFixture.enabled))
        let diagnostics = report.fontDiagnostics
        #expect(diagnostics.contains { $0.confidence == .authoritativeLibass && $0.requestedFont == name && $0.isFallback })
        #expect(diagnostics.contains { $0.confidence == .authoritativeLibass && $0.missingCharacters.contains("\u{10FFFD}") })
        #expect(diagnostics.contains { $0.confidence == .complexShapingQualified })
        #expect(!diagnostics.contains { $0.confidence == .coreTextBasicMapping })
    }

    @Test func cancellation() async throws {
        var input = request(ASSFixture.busyLines)
        input.times = ASSFixture.cancellationTimes
        try await ASSFixture.cancellation(PsychoFrameTools.inspectASS(input))
    }

    @Test func videoComposite() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try ASSMovie.data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var input = request([ASSFixture.box(80, 90, color: "0000FF")])
        input.times = .seconds([0])
        input.mediaSource = .file(url)
        input.includeCompositedFrame = true
        input.output = .init(size: .init(width: 32, height: 18), kernel: .point)
        let report = try await PsychoFrameTools.inspectASSBatch(input)
        #expect(report.videoStatistics?.decodedFrames == 1)
        let frame = try #require(report.samples.first?.compositedFrame)
        #expect(frame.size.width == 32)
        #expect(frame.storage == .rgba8)
        let offset = frame.bytesPerRow * 9 + 8 * 4
        #expect(Array(frame.data[offset..<(offset + 4)]) == [255, 0, 0, 255])
        #expect((120...140).contains(Int(frame.data[0])))
        #expect(frame.data[3] == 255)
    }
}

// One constant neutral-gray, 64x48 AVC picture made of twelve I_PCM macroblocks.
private enum ASSMovie {
    static func word(_ value: Int) -> Data {
        withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
    }

    static func box(_ type: String, _ parts: Data...) -> Data {
        let payload = parts.reduce(Data(), +)
        return word(payload.count + 8) + Data(type.utf8) + payload
    }

    private static func pack(_ bits: String) -> Data {
        var result = Data()
        var byte: UInt8 = 0
        for (index, bit) in bits.enumerated() {
            byte = byte << 1 | (bit == "1" ? 1 : 0)
            if index % 8 == 7 { result.append(byte) }
        }
        if bits.count % 8 != 0 { result.append(byte << (8 - bits.count % 8)) }
        return result
    }

    private static func avc() -> (Data, Data) {
        // Baseline, POC type 2, progressive 4 x 3 macroblocks, limited-range BT.709 VUI.
        let geometry = "110110100" + "00100" + "011" + "110"
        let vui = "100110101" + "000000010000000100000001" + "000000"
        let sps = Data([0x67, 66, 0, 10]) + pack(geometry + vui + "1")
        let pps = Data([0x68]) + pack("11001110001110001")
        var config = Data([1, 66, 0, 10, 255, 225, 0, UInt8(sps.count)])
        config += sps
        config += Data([1, 0, UInt8(pps.count)]) + pps
        var slice = Data([0x65])
        for index in 0..<12 {
            let header = index == 0 ? "1011100001001" : ""
            slice += pack(header + "000011010")
            slice += Data(repeating: 128, count: 384)
        }
        slice.append(128)
        return (box("avcC", config), word(slice.count) + slice)
    }

    static func data() -> Data {
        let zero = word(0)
        let one = word(1)
        let scale = word(1_000)
        let fixed = word(65_536)
        let matrix = [fixed, zero, zero, zero, fixed, zero, zero, zero, word(0x40000000)].reduce(Data(), +)
        let file = box("ftyp", Data("isom".utf8), zero, Data("isomavc1".utf8))
        let (config, sample) = avc()
        let movie = box("mvhd", Data(count: 12), scale, scale, fixed, word(0x01000000), Data(count: 8), matrix, Data(count: 24), word(2))
        let track = box("tkhd", word(7), zero, zero, one, zero, scale, Data(count: 16), matrix, word(64 << 16), word(48 << 16))
        let media = box("mdhd", Data(count: 12), scale, scale, zero)
        let handler = box("hdlr", zero, zero, Data("vide".utf8), Data(count: 13))
        let entry = box("avc1", zero, one, Data(count: 16), word(64 << 16 | 48), word(72 << 16), word(72 << 16),
                        zero, Data([0, 1]), Data(count: 32), word(0x0018FFFF), config)
        let table = box("stbl", box("stsd", zero, one, entry), box("stts", zero, one, one, scale),
                        box("stsc", zero, one, one, one, one), box("stsz", zero, word(sample.count), one),
                        box("stco", zero, one, word(file.count + 8)))
        let info = box("minf", box("vmhd", one, Data(count: 8)), box("dinf", box("dref", zero, one, box("url ", one))), table)
        let container = box("moov", movie, box("trak", track, box("mdia", media, handler, info)))
        return file + box("mdat", sample) + container
    }
}
