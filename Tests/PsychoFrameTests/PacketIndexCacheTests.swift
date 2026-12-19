import Foundation
import Testing
@testable import PsychoFrame

// A one-second 32x32 black AVC baseline movie at 10 fps with IDRs at 0 and 5.
// Embedded so verification requires neither an external encoder nor a system media session.
struct ScanFixture {
    let root: URL
    let url: URL
    var source: MediaSource { .file(url) }
    var directory: URL { root.appending(path: "cache") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        url = root.appending(path: "test.mp4")
        let movie = """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAAHZtZGF0AAAADWWIhA/yYoAAw+yddeAAAAAGQZo4
        H+WAAAAABkGaVAf5YAAAAAVBmmA/ywAAAAVBmoA/ywAAAA1liIIBHyYoAA2IyddeAAAABkGaOB/lgAAAAAZBmlQH+WAAAAAF
        QZpgO8sAAAAFQZqAN8sAAANlbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAoAAAAKAAAAQAAAQAAAAAAAAAAAAAAAAEAAAAA
        AAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAApB0cmFrAAAAXHRr
        aGQAAAADAAAAAAAAAAAAAAABAAAAAAAAKAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAA
        AABAAAAAACAAAAAgAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAACgAAAAAAAABAAAAAAIIbWRpYQAAACBtZGhkAAAAAAAA
        AAAAAAAAAAAoAAAAKABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABs21pbmYA
        AAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAXNzdGJsAAAAz3N0c2QA
        AAAAAAAAAQAAAL9hdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAACAAIABIAAAASAAAAAAAAAABFExhdmM2My4xLjEwMSBs
        aWJ4MjY0AAAAAAAAAAAAAAAAGP//AAAAMmF2Y0MBQsAK/+EAGmdCwArZCWwFqAgICgAAAwACAAADACgeJEyQAQAFaMuDyyAA
        AAATY29scm5jbHgAAQABAAEAAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAAA3AAAANwAAAAGHN0dHMAAAAAAAAAAQAA
        AAoAAAQAAAAAGHN0c3MAAAAAAAAAAgAAAAEAAAAGAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAAKAAAAAQAAADxzdHN6AAAAAAAA
        AAAAAAAKAAAAEQAAAAoAAAAKAAAACQAAAAkAAAARAAAACgAAAAoAAAAJAAAACQAAABRzdGNvAAAAAAAAAAEAAAAwAAAAYXVk
        dGEAAABZbWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAAAsaWxzdAAAACSpdG9vAAAAHGRhdGEA
        AAABAAAAAExhdmY2My4xLjEwMQ==
        """
        let bytes = try #require(Data(base64Encoded: movie, options: .ignoreUnknownCharacters))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try bytes.write(to: url)
    }

    func clean() throws { try FileManager.default.removeItem(at: root) }
}

struct PacketIndexCacheTests {
    private var index: VideoPacketIndex {
        let entries = [
            VideoPacketEntry(frameIndex: 0, pts: -2, dts: -3, duration: 2, isKeyframe: true, flags: 1, byteSize: 512),
            VideoPacketEntry(frameIndex: 1, pts: 0, dts: 0, duration: 3, isKeyframe: false, flags: 0,
                             byteSize: 17, pictType: .b, timestampProvenance: .dtsFallback),
            VideoPacketEntry(frameIndex: 2, pts: 3, dts: 1, duration: 2, isKeyframe: true, flags: 1,
                             byteSize: 216, pictType: .i, timestampProvenance: .interpolated)
        ]
        return .init(entries: entries, timebase: .init(1, 60), startTimePTS: -2,
                     keyframeIndices: [0, 2], isVariableFrameRate: true)
    }

    @Test func persistenceAndMaintenance() async throws {
        let fixture = try ScanFixture()
        defer { try? fixture.clean() }
        let key = try MediaSourceFingerprint(for: fixture.source)
        let cache = try PacketIndexCache(directory: fixture.directory)
        #expect(try await cache.lookup(for: key) == nil)
        try await cache.store(index, for: key)
        let reopened = try PacketIndexCache(directory: fixture.directory)
        let restored = try await reopened.lookup(for: key)
        #expect(restored == index)
        #expect(restored?.entries == index.entries)
        #expect(restored?.nearestKeyframe(toPTS: 2)?.frameIndex == 0)
        #expect(try await reopened.statistics().hits == 1)
        try await reopened.invalidate(for: fixture.source)
        #expect(try await reopened.lookup(for: key) == nil)
        let unrelated = fixture.directory.appending(path: "keep")
        try Data([1]).write(to: unrelated)
        try await reopened.store(index, for: key)
        try await reopened.clearAll()
        #expect(try await reopened.statistics().totalBytes == 0)
        #expect(try Data(contentsOf: unrelated) == Data([1]))
    }

    @Test(arguments: ["size", "mtime", "head", "tail"])
    func revisionChanges(_ change: String) async throws {
        let fixture = try ScanFixture()
        defer { try? fixture.clean() }
        let cache = try PacketIndexCache(directory: fixture.directory)
        let mode: PacketIndexFingerprintMode = ["head", "tail"].contains(change) ? .metadataAndBoundarySample : .metadataOnly
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        var bytes = Data(repeating: 42, count: 200_000)
        try bytes.write(to: fixture.url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fixture.url.path)
        let initial = try MediaSourceFingerprint(for: fixture.source, mode: mode)
        let metadata = try MediaSourceFingerprint(for: fixture.source)
        try await cache.store(index, for: initial)
        if change == "size" { bytes.append(0) }
        if change == "head" { bytes[0] = 1 }
        if change == "tail" { bytes[199_999] = 1 }
        try bytes.write(to: fixture.url)
        let modified = change == "mtime" ? date.addingTimeInterval(1) : date
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: fixture.url.path)
        if mode == .metadataAndBoundarySample { #expect(try MediaSourceFingerprint(for: fixture.source) == metadata) }
        let changed = try MediaSourceFingerprint(for: fixture.source, mode: mode)
        #expect(changed != initial)
        #expect(try await cache.lookup(for: changed) == nil)
    }

    @Test(arguments: ["schema", "digest", "truncated"])
    func damagedRecord(_ damage: String) async throws {
        let fixture = try ScanFixture()
        defer { try? fixture.clean() }
        let cache = try PacketIndexCache(directory: fixture.directory)
        let key = try MediaSourceFingerprint(for: fixture.source)
        try await cache.store(index, for: key)
        let urls = try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil)
        let url = try #require(urls.first)
        var data = try Data(contentsOf: url)
        switch damage {
        case "schema": data[7] = 2
        case "digest": data[data.count - 1] ^= 1
        default: data = data.prefix(9)
        }
        try data.write(to: url)
        #expect(try await cache.lookup(for: key) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(try await cache.statistics().corruptionRecoveries == 1)
        try await cache.store(index, for: key)
        #expect(try await cache.lookup(for: key) == index)
    }

    @Test func leastRecentlyUsed() async throws {
        let fixture = try ScanFixture()
        defer { try? fixture.clean() }
        let keys = try (0..<3).map { number in
            let url = fixture.root.appending(path: "\(number).mp4")
            try FileManager.default.copyItem(at: fixture.url, to: url)
            return try MediaSourceFingerprint(for: .file(url))
        }
        let initial = try PacketIndexCache(directory: fixture.directory)
        for key in keys { try await initial.store(index, for: key) }
        let cap = try await initial.statistics().totalBytes - 1
        let cache = try PacketIndexCache(directory: fixture.directory, maxBytes: cap)
        #expect(try await cache.lookup(for: keys[0]) == index)
        try await cache.prune()
        #expect(try await cache.lookup(for: keys[1]) == nil)
        #expect(try await cache.lookup(for: keys[0]) == index)
        #expect(try await cache.lookup(for: keys[2]) == index)
        let stats = try await cache.statistics()
        #expect(stats.evictions == 1)
        #expect(stats.totalBytes <= cap)
    }

    @Test func realDemux() async throws {
        let fixture = try ScanFixture()
        defer { try? fixture.clean() }
        let cache = try PacketIndexCache(directory: fixture.directory)
        let first = try await PsychoFrameTools.indexVideoPacketsCached(for: fixture.source, cache: cache)
        let second = try await PsychoFrameTools.indexVideoPacketsCached(for: fixture.source, cache: cache)
        #expect(!first.wasCacheHit)
        #expect(second.wasCacheHit)
        #expect(first.index == second.index)
        #expect(first.index.count == 10)
        #expect(first.index.keyframeIndices == [0, 5])
        #expect(first.fingerprint == second.fingerprint)
        #expect(first.provenance.source.fingerprint == first.fingerprint.revision)
    }
}
