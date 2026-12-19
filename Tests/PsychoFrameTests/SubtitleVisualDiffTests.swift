import Foundation
@testable import PsychoFrame
import Testing

struct SubtitleVisualDiffTests {
    private func request(_ left: [String], _ right: [String]) -> SubtitleVisualDiffRequest {
        .init(baseline: ASSFixture.script(left), candidate: ASSFixture.script(right), canvasSize: ASSFixture.size,
              times: .seconds([0.5]), configuration: ASSFixture.enabled)
    }

    private func sample(_ input: SubtitleVisualDiffRequest) async throws -> SubtitleVisualDiffSample {
        var iterator = PsychoFrameTools.diffASSVisuals(input).makeAsyncIterator()
        let value = try await iterator.next()
        return try #require(value)
    }

    @Test func identical() async throws {
        let line = ASSFixture.line("Identical")
        let result = try await sample(request([line], [line]))
        #expect(result.kind == .identical)
        #expect(result.differingPixelCount == 0)
        #expect(result.changedBounds == nil)
        #expect(result.changedRegions.isEmpty)
        #expect(result.diffBuffer == nil)
    }

    @Test func translation() async throws {
        let result = try await sample(request([ASSFixture.box()], [ASSFixture.box(120, 70)]))
        #expect(result.kind == .layoutShifted)
        #expect(result.differingPixelCount == 1_600)
        #expect(result.changedBounds == CGRect(x: 40, y: 50, width: 120, height: 40))
        #expect(result.changedRegions == [CGRect(x: 40, y: 50, width: 40, height: 20),
                                          CGRect(x: 120, y: 70, width: 40, height: 20)])
        #expect(result.layoutDelta?.dx == 80)
        #expect(result.layoutDelta?.dy == 20)
    }

    @Test func colorChange() async throws {
        var input = request([ASSFixture.box()], [ASSFixture.box(color: "0000FF")])
        input.includeDiffBuffer = true
        let result = try await sample(input)
        #expect(result.kind == .stylingOrGlyphChanged)
        #expect(result.maxChannelDelta == 255)
        #expect(result.differingPixelCount == 800)
        #expect(result.differingPixelFraction == 800.0 / 57_600)
        let expectedMean = 408_000.0 / 230_400.0
        #expect(result.meanAbsoluteDelta == expectedMean)
        #expect(result.changedBounds == CGRect(x: 40, y: 50, width: 40, height: 20))
        let image = try #require(result.diffBuffer)
        #expect(image.storage == .rgba8)
        let offset = image.bytesPerRow * 50 + 40 * 4
        #expect(Array(image.data[offset..<(offset + 4)]) == [255, 0, 255, 255])
        #expect(image.data[offset - 1] == 0)
    }

    @Test func mixedChange() async throws {
        let result = try await sample(request([ASSFixture.box()], [ASSFixture.box(90, 80, color: "0000FF")]))
        #expect(result.kind == .mixed)
    }

    @Test(arguments: [true, false])
    func changedDialogue(added: Bool) async throws {
        let lines = [ASSFixture.line("Visible")]
        let result = try await sample(added ? request([], lines) : request(lines, []))
        #expect(result.kind == (added ? .contentAdded : .contentRemoved))
        #expect(result.differingPixelCount > 0)
    }

    @Test func transitionUnion() async throws {
        var input = request([ASSFixture.line("One")], [ASSFixture.line("Two", start: 4, end: 6)])
        input.times = .transitionsAndMidpoints
        let report = try await PsychoFrameTools.compareASSVisuals(input)
        #expect(report.sampleCount == 6)
        #expect(report.differingTimestamps.map(\.normalizedPTS) == [0, 1_000, 4_000, 5_000])
        #expect(report.changedSpanCount == 2)
        #expect(report.maxChannelDelta == 255)
        #expect(report.meanAbsoluteDelta > 0)
        #expect(report.provenance.source.fingerprint.count == 129)
    }

    @Test func cancellation() async throws {
        var input = request(ASSFixture.busyLines, [])
        input.times = ASSFixture.cancellationTimes
        try await ASSFixture.cancellation(PsychoFrameTools.diffASSVisuals(input))
    }
}
