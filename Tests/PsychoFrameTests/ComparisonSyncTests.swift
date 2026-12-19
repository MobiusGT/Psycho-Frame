import CoreMedia
import Foundation
import Metal
import Synchronization
import Testing
@testable import PsychoFrame

final class FrameEvents<Element: Sendable>: Sendable {
    private let values = Mutex<[Element]>([])
    func add(_ element: Element) { values.withLock { $0.append(element) } }
    var all: [Element] { values.withLock { $0 } }

    func wait(_ predicate: @Sendable (Element) -> Bool) async throws -> Element {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            if let found = all.first(where: predicate) { return found }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw ComparisonFailure.missingFrame
    }
}

struct ComparisonSyncTests {
    @Test func mapping() throws {
        let t = RationalTime(milliseconds: 100)
        #expect(ComparisonOffset.none.mapLeaderToFollower(pts: t)?.pts == t)
        #expect(ComparisonOffset.frames(-2).mapLeaderToFollower(pts: t, frameIndex: 5)?.frameIndex == 3)
        #expect(ComparisonOffset.ptsDelta(t).mapLeaderToFollower(pts: t)?.pts.cmTime == CMTime(value: 1, timescale: 5))
        let offset = ComparisonOffset.piecewise(.init(segments: [
            .init(leaderStartPTS: .init(milliseconds: 0), leaderEndPTS: t, frameOffset: 3),
            .init(leaderStartPTS: t, leaderEndPTS: .init(milliseconds: 200), followerStartPTS: .init(milliseconds: 500),
                  speedRatio: 2, kind: .speedAdjusted),
            .init(leaderStartPTS: .init(milliseconds: 200), leaderEndPTS: .init(milliseconds: 300), kind: .unmatchedGap)
        ]))
        #expect(offset.mapLeaderToFollower(pts: .init(milliseconds: 40), frameIndex: 1)?.frameIndex == 4)
        #expect(offset.mapLeaderToFollower(pts: .init(milliseconds: 150))?.pts.cmTime == CMTime(value: 3, timescale: 5))
        #expect(offset.mapLeaderToFollower(pts: .init(milliseconds: 200)) == nil)
        #expect(try JSONDecoder().decode(ComparisonOffset.self, from: JSONEncoder().encode(offset)) == offset)
    }

    @Test func unequalRates() {
        let packets: [VideoPacketEntry] = (0..<4).map {
            .init(frameIndex: $0, pts: Int64($0 + 10), dts: Int64($0 + 10), duration: 1, isKeyframe: true, flags: 0)
        }
        let index = VideoPacketIndex(entries: packets, timebase: .init(1, 25), startTimePTS: 10,
                                     keyframeIndices: [0, 1, 2, 3], isVariableFrameRate: false)
        let pts = RationalTime(rawPTS: 1, timebase: .init(1, 30))
        #expect(index.match(pts: pts, policy: UnequalFrameRatePolicy.strictMatchOnly.matchPolicy) == nil)
        #expect(index.match(pts: pts, policy: UnequalFrameRatePolicy.nearestPresentationTime.matchPolicy)?.frameIndex == 1)
        #expect(index.match(pts: pts, policy: UnequalFrameRatePolicy.previousFrame.matchPolicy)?.frameIndex == 0)
        #expect(index.match(pts: pts, policy: UnequalFrameRatePolicy.nextFrame.matchPolicy)?.frameIndex == 1)
        #expect(index.match(pts: .init(milliseconds: 20), policy: .nearest)?.frameIndex == 0)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func staleAndRefinement() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pairer = ReferenceComparisonPairer()
        let a = UUID(), b = UUID()
        let token = ComparisonSyncToken(syncGenerationID: 7)
        pairer.begin(token, leaderDecoderID: a, followerDecoderID: b)
        let fast = try hardwareFixture(device, identity: testIdentity(token, decoder: a, path: .hardware))
        #expect(pairer.submit(fast, slot: .leader) == nil)
        for (bad, decoder) in [(ComparisonSyncToken(syncGenerationID: 6), b), (.init(syncGenerationID: 7), b), (token, UUID())] {
            let stale = try hardwareFixture(device, identity: testIdentity(bad, decoder: decoder, path: .hardware))
            #expect(pairer.submit(stale, slot: .follower) == nil)
        }
        func raw(_ decoder: UUID) throws -> TappedMetalFrame {
            let id = testIdentity(token, decoder: decoder, path: .softwareRaw)
            return try .init(softwareFrame: metricFixture(42, identity: id), device: device)
        }
        let second = try raw(b)
        #expect(pairer.submit(second, slot: .follower) == nil)
        let slow = try hardwareFixture(device, identity: testIdentity(token, decoder: b, path: .hardware))
        guard case .paired(_, _, token, .hardware, _, _) = pairer.submit(slow, slot: .follower)
        else { Issue.record("Missing fast pair"); return }
        guard case .paired(_, _, token, .softwareRaw, _, _) = pairer.submit(try raw(a), slot: .leader)
        else { Issue.record("Missing refined pair"); return }
        let mixed = ReferenceComparisonPairer(allowMixedDecodePaths: true)
        mixed.begin(token, leaderDecoderID: a, followerDecoderID: b)
        #expect(mixed.submit(fast, slot: .leader) == nil)
        #expect(mixed.submit(second, slot: .follower) != nil)
    }

    @Test func unresolved() {
        let pairer = ReferenceComparisonPairer()
        for reason in [ComparisonFailure.unmatchedGap, .missingFrame, .decodeFailure] {
            let token = ComparisonSyncToken.next()
            pairer.begin(token, leaderDecoderID: UUID(), followerDecoderID: UUID())
            guard case .unresolved(nil, nil, token, reason) = pairer.unresolved(token, reason: reason)
            else { Issue.record("Failure was lost"); return }
            #expect(pairer.unresolved(token, reason: reason) == nil)
        }
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    @MainActor func indexedTransport() async throws {
        let url = try PCMClip.write(count: 20) { i, _, _ in 40 + i }
        defer { try? FileManager.default.removeItem(at: url) }
        let config = PsychoFrameConfiguration(enabledCapabilities: [.packetIndex, .gopRingBuffer, .dualSourceMetalTap, .clockSync],
                                              decoderPolicy: .hardwarePlayRawPause, audioOutputEnabled: false)
        let a = PsychoFrameController(configuration: config), b = PsychoFrameController(configuration: config)
        try await a.open(.file(url))
        try await b.open(.file(url))
        let events = FrameEvents<ReferenceComparisonResult>()
        try a.setReferenceComparisonHandler { events.add($0) }
        a.attachFollower(b, offset: .frames(2))
        let first = try await a.stepBoth(delta: 1)
        #expect(a.currentFrameIndex == 1 && b.currentFrameIndex == 3)
        let index = try #require(a.packetIndex)
        let second = try await a.seekBoth(to: index.rationalTime(for: index.entries[11]), exact: true, matchPolicy: .exact)
        #expect(second.syncGenerationID > first.syncGenerationID && second.requestID != first.requestID)
        #expect(a.currentFrameIndex == 11 && b.currentFrameIndex == 13)
        for path in [ActiveDecodePath.hardware, .softwareRaw] {
            _ = try await events.wait {
                if case .paired(let left, let right, second, path, _, .exact) = $0 {
                    return left.frameIndex == 11 && right.frameIndex == 13
                }
                return false
            }
        }
        let third = try await a.stepBoth(delta: 9)
        guard case .unresolved(_, _, third, .outOfRange) = events.all.last else {
            Issue.record("Expected an explicit range miss")
            return
        }
        #expect(a.currentFrameIndex == 11 && b.currentFrameIndex == 13)
        await a.close()
        await b.close()
    }
}
