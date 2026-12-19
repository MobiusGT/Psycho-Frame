import CReelDeps
import Foundation
import Testing
@testable import PsychoFrame

struct HDRTimelineTests {
    private let source = MediaSource.file(URL(filePath: "/synthetic.mp4"))
    private let sdr = ColorMetadata(primaries: "bt709", transferFunction: "bt709", yCbCrMatrix: "bt709",
                                    range: .limited, chromaLocation: "left", bitDepth: 8)
    private let pq = ColorMetadata(primaries: "bt2020", transferFunction: "smpte2084", yCbCrMatrix: "bt2020nc",
                                   range: .full, chromaLocation: "center", bitDepth: 10)

    private func time(_ frame: Int) -> RationalTime { .init(rawPTS: Int64(frame), timebase: .init(1, 24)) }

    private func span(_ start: Int, _ end: Int) -> HDRFrameSpan {
        .init(firstFrame: start, lastFrame: end, firstPTS: time(start), lastPTS: time(end))
    }

    private func observation(_ frame: Int, _ color: ColorMetadata, area: UInt16? = nil,
                             luma: DolbyVisionL1Sample? = nil, scene: HDR10PlusMetadata? = nil) -> HDRMetadataTimelineUpdate {
        let offsets = area.map { value in
            var level = AVDOVIDmLevel5()
            level.top_offset = value
            level.bottom_offset = value
            return DolbyVisionLevel5Metadata(level)
        }
        return .init(frameIndex: frame, pts: time(frame), color: .init(perFrame: color),
                     state: .init(color: color, dolbyVisionHeader: nil, hdr10Plus: scene), level1: luma, level5: offsets)
    }

    @Test func sixFieldSwitch() {
        var timeline = HDRTimelineAccumulator(.init(source: source))
        let before = observation(0, sdr).state
        let after = observation(2, pq).state
        for frame in 0..<5 { timeline.observe(observation(frame, frame < 2 ? sdr : pq)) }
        let report = timeline.report()
        #expect(report.formats == [.sdr, .hdr10])
        #expect(report.changes == [.init(frameIndex: 2, pts: time(2), previous: before, current: after)])
        #expect(report.spans == [.init(range: span(0, 1), state: before), .init(range: span(2, 4), state: after)])
    }

    @Test func activeArea() throws {
        var timeline = HDRTimelineAccumulator(.init(source: source))
        for (index, value) in [UInt16(0), 0, 140, 140, 0].enumerated() {
            timeline.observe(observation(index, pq, area: value))
        }
        let areas = timeline.report().activeAreaSpans
        #expect(areas.map(\.range) == [span(0, 1), span(2, 3), span(4, 4)])
        #expect(areas.map(\.offsets.topOffset) == [0, 140, 0])
        #expect(areas.map(\.offsets.bottomOffset) == [0, 140, 0])
        #expect(areas.allSatisfy { $0.offsets.leftOffset == 0 && $0.offsets.rightOffset == 0 })
        #expect(timeline.report().changes.isEmpty)
    }

    @Test(arguments: [true, false])
    func luminance(_ retain: Bool) throws {
        var timeline = HDRTimelineAccumulator(.init(source: source, l1ChangeThreshold: 10, retainL1Samples: retain))
        let values: [(UInt16, UInt16, UInt16)] = [(2, 900, 300), (1, 905, 298), (3, 910, 305), (4, 904, 280)]
        let curve = values.enumerated().map { index, value in
            DolbyVisionL1Sample(frameIndex: index, pts: time(index), minPQ: value.0, maxPQ: value.1, avgPQ: value.2)
        }
        for sample in curve { timeline.observe(observation(sample.frameIndex, pq, luma: sample)) }
        let report = timeline.report()
        let summary = try #require(report.l1Summary)
        #expect(summary.count == 4)
        #expect(summary.minPQ == 1...4)
        #expect(summary.maxPQ == 900...910)
        #expect(summary.avgPQ == 280...305)
        #expect(summary.changePoints == [curve[0], curve[2], curve[3]])
        #expect(report.l1Samples == (retain ? curve : nil))
    }

    @Test func sceneChanges() {
        func scene(_ peak: Int32, _ tone: UInt8) -> HDR10PlusMetadata {
            var value = AVDynamicHDRPlus()
            value.num_windows = 1
            value.params.0.maxscl.0 = AVRational(num: peak, den: 1_000)
            value.params.0.average_maxrgb = AVRational(num: peak / 2, den: 1_000)
            value.params.0.tone_mapping_flag = tone
            return HDR10PlusMetadata(copying: value)
        }
        let first = scene(600, 0)
        let second = scene(900, 1)
        var timeline = HDRTimelineAccumulator(.init(source: source))
        for index in 0..<4 { timeline.observe(observation(index, pq, scene: index < 2 ? first : second)) }
        timeline.observe(observation(4, pq))
        timeline.observe(observation(5, pq, scene: second))
        let report = timeline.report()
        #expect(report.hdr10PlusSpans == [.init(range: span(0, 1), metadata: first),
                                         .init(range: span(2, 3), metadata: second),
                                         .init(range: span(5, 5), metadata: second)])
        #expect(report.hdr10PlusSpans.map(\.hasToneMappingCurve) == [false, true, true])
        #expect(report.changes.map(\.frameIndex) == [2, 4, 5])
        #expect(report.formats == [.hdr10, .hdr10Plus])
    }

    @Test func movieAndInclusiveRange() async throws {
        let fixture = try ScanFixture()
        defer { try? fixture.clean() }
        let report = try await PsychoFrameTools.scanHDRMetadataTimeline(.init(source: fixture.source))
        #expect(report.frameCount == 10)
        #expect(report.formats == [.sdr])
        #expect(report.spans.count == 1)
        #expect(report.changes.isEmpty)
        #expect(report.spans.first?.state.color.primaries == "bt709")
        let range = RationalTime(milliseconds: 200)...RationalTime(milliseconds: 800)
        let request = HDRMetadataTimelineRequest(source: fixture.source, timeRange: range, frameStride: 2)
        var frames = [Int]()
        for try await update in PsychoFrameTools.streamHDRMetadataTimeline(request) { frames.append(update.frameIndex) }
        #expect(frames == [2, 4, 6, 8])
        let limited = try await PsychoFrameTools.scanHDRMetadataTimeline(request)
        #expect(limited.frameCount == 4)
        #expect(limited.spans.first?.range.lastFrame == 8)
    }

    @Test func cancellation() async throws {
        let fixture = try ScanFixture()
        defer { try? fixture.clean() }
        let request = HDRMetadataTimelineRequest(source: fixture.source)
        let task = Task {
            var frames = [Int]()
            do {
                for try await update in PsychoFrameTools.streamHDRMetadataTimeline(request) {
                    frames.append(update.frameIndex)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            } catch is CancellationError {}
            return frames
        }
        #expect(try await task.value == [0])
    }
}
