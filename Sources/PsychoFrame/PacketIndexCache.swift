import CryptoKit
import Foundation
import zlib

/// Evidence used to validate a persistent packet index.
public enum PacketIndexFingerprintMode: String, Sendable, Hashable, Codable {
    /// Compare canonical selection, byte lengths and modification times without reading media payload.
    case metadataOnly
    /// Additionally hash up to 64 KiB at each end of each component, without overlapping reads.
    case metadataAndBoundarySample
}

/// Validation policy for a cached demux pass.
public struct PacketIndexCacheOptions: Sendable, Hashable, Codable {
    /// Source evidence required even on a hit.
    public let fingerprintMode: PacketIndexFingerprintMode

    /// Defaults to metadata alone for high latency filesystems.
    public init(fingerprintMode: PacketIndexFingerprintMode = .metadataOnly) {
        self.fingerprintMode = fingerprintMode
    }
}

private func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// A path- and selection-specific revision of a file or disc source.
public struct MediaSourceFingerprint: Sendable, Hashable, Codable {
    /// SHA-256 of the canonical path and title, playlist and angle selection.
    public let identity: String
    /// SHA-256 of the selection and component evidence.
    public let revision: String
    /// Validation policy used to collect the evidence.
    public let mode: PacketIndexFingerprintMode

    static func key(_ source: MediaSource) -> String {
        let selection: String
        func path(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
        switch source {
        case .file(let url): selection = "file/\(path(url))"
        case .dvdTitle(let url, let title, let angle): selection = "dvd/\(title)/\(angle)/\(path(url))"
        case .bdmvPlaylist(let url, let playlist, let angle): selection = "bd/\(playlist)/\(angle)/\(path(url))"
        }
        return digest(Data(selection.utf8))
    }

    /// Reads component metadata and, when requested, bounded samples. Performs synchronous filesystem I/O.
    public init(for source: MediaSource, mode: PacketIndexFingerprintMode = .metadataOnly) throws {
        identity = Self.key(source)
        self.mode = mode
        var evidence = Data((identity + mode.rawValue).utf8)
        for url in try Self.components(source).sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            let file = url.resolvingSymlinksInPath()
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard let size = values.fileSize, size >= 0, let date = values.contentModificationDate else {
                throw CocoaError(.fileReadUnknown)
            }
            evidence.append(contentsOf: "\(file.path.utf8.count):\(file.path):\(size):\(date.timeIntervalSinceReferenceDate.bitPattern):".utf8)
            if mode == .metadataAndBoundarySample {
                evidence.append(contentsOf: try Self.sample(file, size: size))
            }
        }
        revision = digest(evidence)
    }

    private static func components(_ source: MediaSource) throws -> [URL] {
        func files(_ directory: URL, _ extensions: Set<String>) throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [
                .fileSizeKey, .contentModificationDateKey
            ]).filter { extensions.contains($0.pathExtension.lowercased()) }
        }
        switch source {
        case .file(let url): return [url.standardizedFileURL]
        case .dvdTitle(let folder, _, _):
            return try files(DVDFolderResolver.resolve(folder).videoTSURL, ["ifo", "vob"])
        case .bdmvPlaylist(let folder, let playlist, _):
            guard let root = BDMVFolderResolver.locate(folder)?.bdmvURL else { throw CocoaError(.fileNoSuchFile) }
            // Conservatively include all clips so alternate angles and repeated PlayItems need no MPLS parse.
            let lists = try files(root.appending(path: "PLAYLIST"), ["mpls"])
            let selected = lists.filter { Int($0.deletingPathExtension().lastPathComponent) == playlist }
            guard !selected.isEmpty else { throw CocoaError(.fileNoSuchFile) }
            return try selected + files(root.appending(path: "CLIPINF"), ["clpi"]) + files(root.appending(path: "STREAM"), ["m2ts"])
        }
    }

    private static func sample(_ url: URL, size: Int) throws -> SHA256.Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = min(size, 65_536)
        let tail = min(size - head, 65_536)
        var data = try handle.read(upToCount: head) ?? Data()
        if tail > 0 {
            try handle.seek(toOffset: UInt64(size - tail))
            data.append(try handle.read(upToCount: tail) ?? Data())
        }
        guard data.count == head + tail else { throw CocoaError(.fileReadUnknown) }
        return SHA256.hash(data: data)
    }
}

/// Counters since opening this actor and the current size of managed records.
public struct PacketIndexCacheStatistics: Sendable, Hashable, Codable {
    /// Successfully validated records.
    public internal(set) var hits: UInt64 = 0
    /// Absent, stale or invalid records.
    public internal(set) var misses: UInt64 = 0
    /// Records removed to satisfy the byte limit.
    public internal(set) var evictions: UInt64 = 0
    /// Damaged or unsupported records discarded.
    public internal(set) var corruptionRecoveries: UInt64 = 0
    /// Compressed file lengths including headers.
    public internal(set) var totalBytes: UInt64 = 0
}

/// A validated index and evidence of how it was obtained.
public struct CachedVideoPacketIndex: Sendable, Hashable {
    /// Presentation-ordered packets.
    public let index: VideoPacketIndex
    /// True when no demux pass was needed.
    public let wasCacheHit: Bool
    /// Revision checked for this operation.
    public let fingerprint: MediaSourceFingerprint
    /// Processing environment and source revision.
    public let provenance: ProcessingProvenance
}

private struct PacketRecord: Codable {
    let fingerprint: MediaSourceFingerprint
    let index: VideoPacketIndex

    // PFPI, big-endian UInt32 schema, UInt64 expanded length, zlib body, SHA-256 over all preceding bytes.
    static let header = Data([0x50, 0x46, 0x50, 0x49, 0, 0, 0, 1])
    static let limit = 512 * 1_024 * 1_024

    func encoded() throws -> Data? {
        let raw = try JSONEncoder().encode(self)
        guard raw.count <= Self.limit else { return nil }
        var count = compressBound(UInt(raw.count))
        var body = Data(count: Int(count))
        let status = body.withUnsafeMutableBytes { output in
            raw.withUnsafeBytes { input in
                compress2(output.bindMemory(to: UInt8.self).baseAddress, &count,
                          input.bindMemory(to: UInt8.self).baseAddress, UInt(input.count), Z_BEST_SPEED)
            }
        }
        guard status == Z_OK else { throw CocoaError(.fileWriteUnknown) }
        var data = Self.header
        withUnsafeBytes(of: UInt64(raw.count).bigEndian) { data.append(contentsOf: $0) }
        data.append(body.prefix(Int(count)))
        data.append(contentsOf: SHA256.hash(data: data))
        return data
    }

    static func decode(_ data: Data) -> Self? {
        guard data.count > 48, data.starts(with: header),
              data.suffix(32).elementsEqual(SHA256.hash(data: data.dropLast(32))) else { return nil }
        let size = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self).bigEndian }
        guard size > 0, size <= limit else { return nil }
        var raw = Data(count: Int(size))
        var count = UInt(size)
        let status = raw.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                uncompress(output.bindMemory(to: UInt8.self).baseAddress, &count,
                           input.bindMemory(to: UInt8.self).baseAddress?.advanced(by: 16), UInt(input.count - 48))
            }
        }
        guard status == Z_OK, count == size, let record = try? JSONDecoder().decode(Self.self, from: raw),
              record.index.keyframeIndices.allSatisfy({ record.index.entries.indices.contains($0) }) else { return nil }
        return record
    }
}

/// Serializes cache operations for one caller-owned directory. Share one actor per directory.
public actor PacketIndexCache {
    /// Maximum combined compressed length. Zero disables storage.
    public let maxBytes: UInt64
    private let directory: URL
    private let manager = FileManager.default
    private var counters = PacketIndexCacheStatistics()
    private var lastAccess = Date.distantPast

    /// Creates the supplied directory if necessary. Existing records survive reopening.
    public init(directory: URL, maxBytes: UInt64 = 512 * 1_024 * 1_024) throws {
        guard directory.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        self.directory = directory
        self.maxBytes = maxBytes
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func location(_ identity: String) -> URL {
        directory.appending(path: "pf-\(digest(Data(identity.utf8))).pfpi")
    }

    private func touch(_ url: URL) throws {
        if lastAccess == .distantPast {
            lastAccess = try files().map(\.access).max() ?? .distantPast
        }
        lastAccess = max(Date(), lastAccess.addingTimeInterval(0.001))
        try manager.setAttributes([.modificationDate: lastAccess], ofItemAtPath: url.path)
    }

    /// Looks up an exact revision. A damaged record is removed and counted as a miss.
    public func lookup(for fingerprint: MediaSourceFingerprint) throws -> VideoPacketIndex? {
        let url = location(fingerprint.identity)
        guard manager.fileExists(atPath: url.path) else { counters.misses += 1; return nil }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size <= compressBound(UInt(PacketRecord.limit)) + 48,
              let record = PacketRecord.decode(try Data(contentsOf: url)) else {
            try manager.removeItem(at: url)
            counters.corruptionRecoveries += 1
            counters.misses += 1
            return nil
        }
        guard record.fingerprint == fingerprint else { counters.misses += 1; return nil }
        try touch(url)
        counters.hits += 1
        return record.index
    }

    /// Atomically replaces the selection's record, then evicts oldest records first.
    public func store(_ index: VideoPacketIndex, for fingerprint: MediaSourceFingerprint) throws {
        guard maxBytes > 0, let data = try PacketRecord(fingerprint: fingerprint, index: index).encoded(),
              data.count <= maxBytes else { return try prune() }
        let url = location(fingerprint.identity)
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
        try touch(url)
        try prune()
    }

    /// Removes the current selection regardless of its revision or fingerprint mode.
    public func invalidate(for source: MediaSource) throws {
        let url = location(MediaSourceFingerprint.key(source))
        if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
    }

    private struct File {
        let url: URL
        let size: UInt64
        let access: Date
    }

    private func files() throws -> [File] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let urls = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        return try urls.compactMap { url in
            guard url.lastPathComponent.wholeMatch(of: /pf-[0-9a-f]{64}\.pfpi/) != nil else { return nil }
            let info = try url.resourceValues(forKeys: keys)
            guard info.isRegularFile == true, let size = info.fileSize, let access = info.contentModificationDate else { return nil }
            return File(url: url, size: UInt64(size), access: access)
        }
    }

    /// Removes only managed records, preserving unrelated directory contents and counters.
    public func clearAll() throws {
        for file in try files() { try manager.removeItem(at: file.url) }
    }

    /// Applies the byte cap in access order, breaking timestamp ties by file name.
    public func prune() throws {
        let records = try files()
        var total = records.reduce(UInt64.zero) { $0 + $1.size }
        guard total > maxBytes else { return }
        for file in records.sorted(by: { ($0.access, $0.url.path) < ($1.access, $1.url.path) }) {
            try manager.removeItem(at: file.url)
            total -= file.size
            counters.evictions += 1
            if total <= maxBytes { break }
        }
    }

    /// Refreshes the on-disk byte count and returns a consistent snapshot.
    public func statistics() throws -> PacketIndexCacheStatistics {
        counters.totalBytes = try files().reduce(0) { $0 + $1.size }
        return counters
    }
}

extension PsychoFrameTools {
    /// Reuses an exact revision or performs the normal demux-only pass. A changing source is never cached.
    @concurrent
    public static func indexVideoPacketsCached(
        for source: MediaSource, cache: PacketIndexCache, options: PacketIndexCacheOptions = .init()
    ) async throws -> CachedVideoPacketIndex {
        try Task.checkCancellation()
        let fingerprint = try MediaSourceFingerprint(for: source, mode: options.fingerprintMode)
        let cached = try await cache.lookup(for: fingerprint)
        let index: VideoPacketIndex
        if let cached {
            index = cached
        } else {
            index = try await indexVideoPackets(source)
            guard try MediaSourceFingerprint(for: source, mode: options.fingerprintMode) == fingerprint else {
                throw CocoaError(.fileReadUnknown)
            }
            try await cache.store(index, for: fingerprint)
        }
        try Task.checkCancellation()
        let time = RationalTime(rawPTS: index.startTimePTS, startPTS: index.startTimePTS, timebase: index.timebase)
        let provenance = analysisProvenance(source, operation: cached == nil ? "packet index" : "packet index cache",
                                            time: time, revision: fingerprint.revision)
        return .init(index: index, wasCacheHit: cached != nil, fingerprint: fingerprint, provenance: provenance)
    }
}
