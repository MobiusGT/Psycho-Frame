import Foundation
import Testing
@testable import PsychoFrame

struct PacketIndexExtensionTests {
    // Three black 32x32 pictures. Build packet boundaries explicitly for independent byte counts.
    private var pictures: [Data] {
        let sequence = bytes("000001b302002013ffffe018000001b5148a00010000000001b800080040")
        let intra = bytes("00000100000ffff8000001b58ffff341800000010113f87d29488b94a522200000010213f87d29488b94a52220")
        let slices = bytes("fffb80000001b5811ff34180000001011279c0000001021279c0")
        return [sequence + intra, bytes("000001000057") + slices, bytes("000001000097") + slices]
    }

    private func bytes(_ hex: String) -> Data {
        var result = Data()
        var remaining = hex[...]
        while remaining.count >= 2, let byte = UInt8(remaining.prefix(2), radix: 16) {
            result.append(byte)
            remaining = remaining.dropFirst(2)
        }
        return result
    }

    private func index(_ data: Data, _ suffix: String) async throws -> [VideoPacketEntry] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + suffix)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await PsychoFrameTools.indexVideoPackets(.file(url)).entries
    }

    @Test func matroskaPresentationTimestamps() async throws {
        func element(_ id: String, _ body: Data) -> Data {
            bytes(id) + Data([0x40, UInt8(body.count)]) + body
        }
        let doc = element("4282", Data("matroska".utf8))
        var data = element("1a45dfa3", doc) + bytes("1853806701ffffffffffffff")
        data += element("1549a966", bytes("2ad7b1830f4240"))
        let track = bytes("d7810173c58101838101") + element("86", Data("V_MPEG2".utf8))
        data += element("1654ae6b", element("ae", track + element("e0", bytes("b08120ba8120"))))
        var cluster = bytes("e78100")
        for (index, picture) in pictures.enumerated() {
            cluster += element("a3", Data([0x81, 0, UInt8(index * 40), index == 0 ? 0x80 : 0]) + picture)
        }
        data += element("1f43b675", cluster)
        let entries = try await index(data, "mkv")
        #expect(entries.map(\.byteSize) == [75, 32, 32])
        #expect(entries.map(\.pictType) == [.i, .unknown, .unknown])
        #expect(entries.map(\.pts) == [0, 40, 80])
        #expect(entries.allSatisfy { $0.timestampProvenance == .pts })
    }

    @Test func elementaryStreamsWithoutPTS() async throws {
        // The reader generates PTS for these untimed MPEG pictures before the index sees them.
        // One 25 fps decode delay at 1/1200000 seconds per tick is 48000 ticks.
        let mpeg = try await index(pictures.reduce(Data(), +), "m2v")
        #expect(mpeg.map(\.byteSize) == [75, 32, 32])
        #expect(mpeg.map(\.pts) == [48_000, 96_000, 144_000])
        #expect(mpeg.map(\.timestampProvenance) == [.pts, .pts, .pts])

        // Exercise the exact selection used by both cached and scanned entries, independent
        // of whether a particular libavformat version fills missing timestamps during probing.
        let explicit = VideoPacketIndexer.timestamp(pts: 0, dts: -1)
        let fallback = VideoPacketIndexer.timestamp(pts: nil, dts: -17)
        let missing = VideoPacketIndexer.timestamp(pts: nil, dts: nil)
        #expect(explicit.0 == 0 && explicit.1 == .pts)
        #expect(fallback.0 == -17 && fallback.1 == .dtsFallback)
        #expect(missing.0 == 0 && missing.1 == .zeroFallback)
    }

    @Test func legacyEntry() {
        let entry = VideoPacketEntry(frameIndex: 0, pts: 7, dts: 6, duration: 1, isKeyframe: true, flags: 1)
        #expect(entry.byteSize == 0 && entry.pictType == .i && entry.timestampProvenance == .pts)
    }
}
