import Foundation
import Testing
@testable import PsychoFrame

struct MediaIntegrityTests {
    private func packet(_ pts: Int64?, _ dts: Int64?, size: Int = 1, corrupt: Bool = false) -> PacketObservation {
        func time(_ ticks: Int64) -> RationalTime { .init(rawPTS: ticks, timebase: .init(1, 1_000)) }
        return .init(pts: pts.map(time), dts: dts.map(time), duration: 40, size: size, corrupt: corrupt)
    }

    @Test func timingAndPayloadEvidence() throws {
        let cases: [(PacketObservation, MediaIntegrityIssueKind, MediaIntegritySeverity)] = [
            (packet(140, 80), .nonMonotonicDTS, .error),
            (packet(80, 140), .nonMonotonicPTS, .warning),
            (packet(2_140, 2_140), .timestampDiscontinuity, .warning),
            (packet(nil, 140), .missingPTS, .warning),
            (packet(140, nil), .missingDTS, .warning),
            (packet(140, 140, corrupt: true), .corruptPacket, .error),
            (packet(140, 140, size: 0), .emptyPacket, .warning)
        ]
        for (observation, kind, severity) in cases {
            var analyzer = PacketAnalyzer(stream: 7, type: "video", codec: "h264")
            let baseline = analyzer.observe(packet(100, 100))
            #expect(baseline.isEmpty)
            let findings = analyzer.observe(observation)
            #expect(findings.count == 1)
            let issue = try #require(findings.first)
            #expect(issue.kind == kind)
            #expect(issue.severity == severity)
            #expect(issue.packetIndex == 1)
            #expect(issue.streamIndex == 7)
            #expect(issue.pts == observation.pts)
            #expect(issue.dts == observation.dts)
            if kind == .timestampDiscontinuity {
                #expect(issue.expectedTime?.rawPTS == 140)
                #expect(issue.deltaSeconds == 2)
            }
        }
    }

    @Test func declaredDuration() throws {
        var analyzer = PacketAnalyzer(stream: 0, type: "audio", codec: "pcm")
        _ = analyzer.observe(packet(100, 100))
        _ = analyzer.observe(packet(140, 140))
        let declared = RationalTime(rawPTS: 1_080, timebase: .init(1, 1_000))
        let result = analyzer.finish(declared: declared)
        let finding = try #require(result)
        #expect(finding.kind == .streamDurationMismatch)
        #expect(finding.severity == .warning)
        #expect(finding.expectedTime == declared)
        #expect(finding.deltaSeconds == -1)
        #expect(analyzer.summary.duration?.rawPTS == 80)
        #expect(analyzer.summary.issueCounts == [.streamDurationMismatch: 1])
    }

    @Test(arguments: [MediaIntegrityScanMode.demuxOnly, .demuxAndDecode])
    func cleanMovie(_ mode: MediaIntegrityScanMode) async throws {
        let fixture = try ScanFixture()
        defer { try? fixture.clean() }
        let request = MediaIntegrityScanRequest(source: fixture.source, mode: mode)
        let report = try await PsychoFrameTools.scanMediaIntegrity(request)
        #expect(report.isClean)
        #expect(report.issues.isEmpty)
        #expect(report.issueCountBySeverity[.error, default: 0] == 0)
        let track = try #require(report.streamSummaries.first)
        #expect(track.codecName == "h264")
        #expect(track.packetCount == 10)
        #expect(track.decodedFrameCount == (mode == .demuxOnly ? 0 : 10))
        let encoded = try JSONEncoder().encode(report)
        #expect(try JSONDecoder().decode(MediaIntegrityReport.self, from: encoded) == report)
        var progress = [MediaIntegrityProgress]()
        for try await update in PsychoFrameTools.streamMediaIntegrity(request) { progress.append(update) }
        #expect(progress.first?.scannedPacketCount == 1)
        #expect(progress.last?.scannedPacketCount == 10)
        #expect(progress.last?.fractionCompleted == 1)
    }

    @Test func cancelAfterFirstPacket() async throws {
        let fixture = try ScanFixture()
        defer { try? fixture.clean() }
        let request = MediaIntegrityScanRequest(source: fixture.source, mode: .demuxAndDecode)
        let task = Task {
            var count = 0
            do {
                for try await _ in PsychoFrameTools.streamMediaIntegrity(request) {
                    count += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            } catch is CancellationError {}
            return count
        }
        #expect(try await task.value == 1)
    }
}
