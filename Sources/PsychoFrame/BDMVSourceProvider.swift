import Foundation
import ReelCore
import ReelEngine

/// Reads Blu-ray structures for cataloging and playback. `FolderBDMVSourceProvider` parses `.mpls`
/// and `.clpi` in Swift; a libbluray or libudfread provider (ISO images) can conform later.
public protocol BDMVSourceProvider: Sendable {
    /// The playable playlists of a disc root, a `BDMV` folder or a `.mpls` file.
    func catalog(at url: URL) throws -> BDMVCatalog
    /// One playlist, read whether or not the catalog filters would keep it.
    func playlist(at url: URL, playlistID: Int) throws -> BDMVPlaylistInfo
    /// Throws `PsychoFrameError.encryptedBDMV` when the clip is AACS or BD+ scrambled.
    func verifyDecrypted(_ clipURL: URL) throws
}

enum BDMVProviderRegistry {
    static let provider: any BDMVSourceProvider = FolderBDMVSourceProvider()
}

/// Pure-Swift provider for decrypted BDMV folders (any letter case) on local or mounted volumes.
public struct FolderBDMVSourceProvider: BDMVSourceProvider {
    /// Playlists shorter than this are menus, logos or warnings, unless every playlist is.
    public static let stubDuration: Int64 = 5 * 90_000
    private static let probeBytes = 64 * 1_024

    /// Creates the folder provider.
    public init() {}

    /// Lists the playable playlists of a disc root, `BDMV` folder or `.mpls` file, filtering stub playlists.
    public func catalog(at url: URL) throws -> BDMVCatalog {
        guard let location = BDMVFolderResolver.locate(url) else {
            throw PsychoFrameError.invalidBDMVFolder("\(url.lastPathComponent) has no BDMV/PLAYLIST folder.")
        }
        let layout = try BDMVLayout(bdmvURL: location.bdmvURL)
        var parsed: [BDMVPlaylistInfo] = []
        for (playlistID, fileURL) in layout.playlists.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            // A damaged or foreign .mpls is left out of the catalog, not fatal to the disc.
            guard let info = try? Self.readPlaylist(fileURL, playlistID: playlistID, layout: layout) else { continue }
            parsed.append(info)
        }
        let playable = parsed.filter { info in
            !info.playItems.isEmpty && info.playItems.allSatisfy { $0.clipURL != nil }
        }
        let full = playable.filter { $0.duration.rawPTS >= Self.stubDuration }
        var seen: Set<[String]> = []
        var kept: [BDMVPlaylistInfo] = []
        for info in full.isEmpty ? playable : full {
            let key = info.playItems.map { "\($0.angleClipIDs.joined(separator: "+"))@\($0.inTime)-\($0.outTime)" }
            if seen.insert(key).inserted { kept.append(info) }
        }
        guard !kept.isEmpty else {
            throw PsychoFrameError.invalidBDMVFolder("\(location.bdmvURL.lastPathComponent) has no playable playlists.")
        }
        var checked: Set<URL> = []
        for info in kept {
            try Task.checkCancellation()
            guard let clip = info.playItems.first?.clipURL, checked.insert(clip).inserted else { continue }
            try verifyDecrypted(clip)
        }
        return BDMVCatalog(rootURL: location.rootURL, bdmvURL: location.bdmvURL, playlists: kept)
    }

    /// Reads one playlist even when ``catalog(at:)`` would filter it out.
    public func playlist(at url: URL, playlistID: Int) throws -> BDMVPlaylistInfo {
        guard let location = BDMVFolderResolver.locate(url) else {
            throw PsychoFrameError.invalidBDMVFolder("\(url.lastPathComponent) has no BDMV/PLAYLIST folder.")
        }
        let layout = try BDMVLayout(bdmvURL: location.bdmvURL)
        guard let fileURL = layout.playlists[playlistID] else { throw PsychoFrameError.bdmvPlaylistNotFound(playlistID) }
        return try Self.readPlaylist(fileURL, playlistID: playlistID, layout: layout)
    }

    /// Throws ``PsychoFrameError/encryptedBDMV(_:)`` when the clip's transport packets are AACS or BD+ scrambled.
    public func verifyDecrypted(_ clipURL: URL) throws {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: clipURL)
        } catch {
            throw PsychoFrameError.bdmvReadFailed("Cannot open \(clipURL.lastPathComponent): \(error.localizedDescription)")
        }
        defer { try? handle.close() }
        let data: Data
        do {
            data = try handle.read(upToCount: Self.probeBytes) ?? Data()
        } catch {
            throw PsychoFrameError.bdmvReadFailed("Cannot read \(clipURL.lastPathComponent): \(error.localizedDescription)")
        }
        if BDMVClipProbe.isScrambled([UInt8](data)) {
            throw PsychoFrameError.encryptedBDMV(clipURL.lastPathComponent)
        }
    }

    static func readPlaylist(_ fileURL: URL, playlistID: Int, layout: BDMVLayout) throws -> BDMVPlaylistInfo {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw PsychoFrameError.bdmvReadFailed("Cannot read \(fileURL.lastPathComponent): \(error.localizedDescription)")
        }
        let raw = try MPLSParser.parse(BDMVBytes([UInt8](data), name: fileURL.lastPathComponent))
        return raw.playlist(id: playlistID, fileURL: fileURL, layout: layout)
    }
}

extension BDMVSourceProvider {
    /// The first clip and the spliced timeline the engine opens for one playlist and angle.
    func openTarget(folderURL: URL, playlistID: Int, angle: Int, catalog: BDMVCatalog?) throws -> (url: URL, inputFormat: InputFormatOptions?) {
        guard folderURL.isFileURL else { throw PsychoFrameError.invalidBDMVFolder("A local file URL is required.") }
        let cached = catalog.flatMap { catalog in
            BDMVFolderResolver.locate(folderURL)?.bdmvURL == catalog.bdmvURL ? catalog.playlist(playlistID) : nil
        }
        return try openTarget(playlist: cached ?? playlist(at: folderURL, playlistID: playlistID), angle: angle)
    }

    /// The first clip and spliced timeline of a parsed playlist, after checking each clip is decrypted.
    func openTarget(playlist info: BDMVPlaylistInfo, angle: Int) throws -> (url: URL, inputFormat: InputFormatOptions?) {
        let timeline = try info.timeline(angle: angle)
        guard let first = timeline.segments.first else { throw PsychoFrameError.bdmvPlaylistNotFound(info.playlistID) }
        var checked: Set<URL> = []
        for segment in timeline.segments where checked.insert(segment.clipURL).inserted {
            try Task.checkCancellation()
            try verifyDecrypted(segment.clipURL)
        }
        return (first.clipURL, InputFormatOptions(formatName: "mpegts", playItems: timeline))
    }
}

extension BDMVPlaylistInfo {
    /// The PlayItems of `angle` as 90 kHz segments, with STN languages and chapter starts.
    func timeline(angle: Int) throws -> PlayItemTimeline {
        guard angle >= 1, angle <= angleCount else {
            throw PsychoFrameError.bdmvAngleOutOfRange(requested: angle, available: angleCount)
        }
        var segments: [PlayItemSegment] = []
        for item in playItems {
            let slot = angle - 1 < item.angleClipURLs.count ? angle - 1 : 0
            guard let url = item.angleClipURLs[slot] else {
                throw PsychoFrameError.bdmvReadFailed("Clip \(item.angleClipIDs[slot]).m2ts is missing.")
            }
            segments.append(PlayItemSegment(
                clipURL: url,
                inTime: Int64(item.inTime) * 2,
                outTime: Int64(item.outTime) * 2,
                clipStartTime: item.clipStartTimes[slot]
            ))
        }
        var languages: [Int: String] = [:]
        for track in videoTracks + audioTracks + subtitleTracks {
            if let code = track.languageCode { languages[track.pid] = code }
        }
        return PlayItemTimeline(segments: segments, languages: languages, chapters: chapters.map(\.startTime.rawPTS))
    }
}

// MARK: Folder layout

/// The files of one `BDMV` folder, matched case-insensitively.
struct BDMVLayout {
    let bdmvURL: URL
    let playlists: [Int: URL]
    let streams: [String: URL]
    let clipInfos: [String: URL]

    init(bdmvURL: URL) throws {
        self.bdmvURL = bdmvURL
        let children = Self.children(of: bdmvURL)
        guard let playlistFolder = children["playlist"] else {
            throw PsychoFrameError.invalidBDMVFolder("\(bdmvURL.lastPathComponent) has no PLAYLIST folder.")
        }
        var playlists: [Int: URL] = [:]
        for (name, url) in Self.children(of: playlistFolder) where name.hasSuffix(".mpls") {
            if let number = Int(name.dropLast(5)) { playlists[number] = url }
        }
        self.playlists = playlists
        streams = children["stream"].map { Self.files(in: $0, extension: ".m2ts") } ?? [:]
        clipInfos = children["clipinf"].map { Self.files(in: $0, extension: ".clpi") } ?? [:]
    }

    func clipURL(_ clipID: String) -> URL? { streams[clipID.lowercased()] }

    /// First presentation time (90 kHz) of the clip's STC sequence `stcID`, when that sequence
    /// starts the file.
    func clipStartTime(_ clipID: String, stcID: Int) -> Int64? {
        guard stcID == 0, let url = clipInfos[clipID.lowercased()],
              let data = try? Data(contentsOf: url) else { return nil }
        return CLPIParser.firstPresentationTime(BDMVBytes([UInt8](data), name: url.lastPathComponent))
    }

    private static func children(of folder: URL) -> [String: URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var result: [String: URL] = [:]
        for url in urls where !url.lastPathComponent.hasPrefix(".") {
            result[url.lastPathComponent.lowercased()] = result[url.lastPathComponent.lowercased()] ?? url
        }
        return result
    }

    private static func files(in folder: URL, extension suffix: String) -> [String: URL] {
        var result: [String: URL] = [:]
        for (name, url) in children(of: folder) where name.hasSuffix(suffix) {
            result[String(name.dropLast(suffix.count))] = url
        }
        return result
    }
}

// MARK: Binary parsing

/// Bounds-checked big-endian reads over one file.
struct BDMVBytes {
    let bytes: [UInt8]
    let name: String

    init(_ bytes: [UInt8], name: String) {
        self.bytes = bytes
        self.name = name
    }

    var count: Int { bytes.count }

    func require(_ offset: Int, _ length: Int, before end: Int? = nil) throws {
        let limit = min(end ?? count, count)
        guard offset >= 0, length >= 0, offset <= limit, length <= limit - offset else {
            throw PsychoFrameError.bdmvReadFailed("\(name) ends early (needed \(length) bytes at offset \(offset)).")
        }
    }

    func u8(_ offset: Int) throws -> Int {
        try require(offset, 1)
        return Int(bytes[offset])
    }

    func u16(_ offset: Int) throws -> Int {
        try require(offset, 2)
        return Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
    }

    func u32(_ offset: Int) throws -> UInt32 {
        try require(offset, 4)
        return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    func ascii(_ offset: Int, _ length: Int) throws -> String {
        try require(offset, length)
        return String(decoding: bytes[offset..<offset + length], as: UTF8.self)
    }
}

/// `.mpls` PlayList, PlayItems, STN table of the first PlayItem and PlayListMark entry marks.
struct MPLSParser {
    struct Item {
        let clipIDs: [String]
        let stcIDs: [Int]
        let inTime: UInt32
        let outTime: UInt32
        let connectionCondition: Int
        let isMultiAngle: Bool
    }

    struct Mark {
        let playItem: Int
        let time: UInt32
    }

    let items: [Item]
    let tracks: [BDMVTrackInfo]
    let marks: [Mark]

    static func parse(_ data: BDMVBytes) throws -> MPLSParser {
        try data.require(0, 40)
        guard try data.ascii(0, 4) == "MPLS" else {
            throw PsychoFrameError.bdmvReadFailed("\(data.name) is not an MPLS playlist.")
        }
        let version = try data.ascii(4, 4)
        guard ["0100", "0200", "0300"].contains(version) else {
            throw PsychoFrameError.bdmvReadFailed("\(data.name) has unknown MPLS version \(version).")
        }
        let listStart = Int(try data.u32(8))
        let markStart = Int(try data.u32(12))
        guard listStart >= 40 else { throw PsychoFrameError.bdmvReadFailed("Invalid PlayList offset.") }
        let listLength = Int(try data.u32(listStart))
        try data.require(listStart + 4, listLength, before: markStart == 0 ? nil : markStart)
        let listEnd = listStart + 4 + listLength
        try data.require(listStart + 4, 6, before: listEnd)
        let itemCount = try data.u16(listStart + 6)
        var cursor = listStart + 10
        var items: [Item] = []
        var tracks: [BDMVTrackInfo] = []
        for index in 0..<itemCount {
            try data.require(cursor, 2, before: listEnd)
            let length = try data.u16(cursor)
            let body = cursor + 2
            let end = body + length
            try data.require(body, length, before: listEnd)
            try data.require(body, 32, before: end)
            let clipID = try data.ascii(body, 5)
            let flags = try data.u16(body + 9)
            let isMultiAngle = flags & 0x0010 != 0
            var clipIDs = [clipID]
            var stcIDs = [try data.u8(body + 11)]
            let inTime = try data.u32(body + 12)
            let outTime = try data.u32(body + 16)
            guard outTime >= inTime else { throw PsychoFrameError.bdmvReadFailed("PlayItem \(index) ends before its in time.") }
            // UO mask (8), random access (1), still mode (1), still time (2).
            var position = body + 32
            if isMultiAngle {
                try data.require(position, 2, before: end)
                let angles = try data.u8(position)
                guard angles > 0 else { throw PsychoFrameError.bdmvReadFailed("Missing PlayItem angles.") }
                position += 2
                try data.require(position, (angles - 1) * 10, before: end)
                for _ in 1..<angles {
                    clipIDs.append(try data.ascii(position, 5))
                    stcIDs.append(try data.u8(position + 9))
                    position += 10
                }
            }
            try data.require(position, 2, before: end)
            let stnLength = try data.u16(position)
            try data.require(position + 2, stnLength, before: end)
            let streams = try parseSTN(data, start: position + 2, end: position + 2 + stnLength)
            if index == 0 { tracks = streams }
            items.append(Item(
                clipIDs: clipIDs, stcIDs: stcIDs, inTime: inTime, outTime: outTime,
                connectionCondition: flags & 0x000F, isMultiAngle: isMultiAngle
            ))
            cursor = end
        }
        var marks: [Mark] = []
        if markStart > 0 {
            let length = Int(try data.u32(markStart))
            try data.require(markStart + 4, length)
            let end = markStart + 4 + length
            try data.require(markStart + 4, 2, before: end)
            let markCount = try data.u16(markStart + 4)
            try data.require(markStart + 6, markCount * 14, before: end)
            for index in 0..<markCount {
                let mark = markStart + 6 + index * 14
                guard try data.u8(mark + 1) == 0x01 else { continue }
                let ref = try data.u16(mark + 2)
                guard ref < itemCount else { continue }
                marks.append(Mark(playItem: ref, time: try data.u32(mark + 4)))
            }
        }
        return MPLSParser(items: items, tracks: tracks, marks: marks)
    }

    /// Primary video, primary audio, and PG plus text subtitle entries.
    private static func parseSTN(_ data: BDMVBytes, start: Int, end: Int) throws -> [BDMVTrackInfo] {
        try data.require(start, 14, before: end)
        let counts = try (0..<8).map { try data.u8(start + 2 + $0) }
        var cursor = start + 14
        var tracks: [BDMVTrackInfo] = []
        for (kind, count) in [(BDMVTrackInfo.Kind.video, counts[0]), (.audio, counts[1]), (.subtitle, counts[2] + counts[6])] {
            for _ in 0..<count {
                try data.require(cursor, 2, before: end)
                let entryLength = try data.u8(cursor)
                try data.require(cursor + 1, entryLength, before: end)
                let entryEnd = cursor + 1 + entryLength
                try data.require(cursor + 1, 1, before: entryEnd)
                let entryType = try data.u8(cursor + 1)
                let pidOffset = switch entryType {
                case 2: 4
                case 3, 4: 3
                default: 2
                }
                try data.require(cursor + pidOffset, 2, before: entryEnd)
                let pid = try data.u16(cursor + pidOffset)
                cursor = entryEnd
                try data.require(cursor, 1, before: end)
                let attributesLength = try data.u8(cursor)
                let attributes = cursor + 1
                try data.require(attributes, attributesLength, before: end)
                cursor += 1 + attributesLength
                try data.require(attributes, 1, before: cursor)
                tracks.append(try track(kind: kind, pid: pid, data: data, attributes: attributes, length: attributesLength))
            }
        }
        return tracks
    }

    private static func track(kind: BDMVTrackInfo.Kind, pid: Int, data: BDMVBytes, attributes: Int, length: Int) throws -> BDMVTrackInfo {
        let coding = try data.u8(attributes)
        func language(at offset: Int) throws -> String? {
            guard offset + 3 <= length else { return nil }
            let code = try data.ascii(attributes + offset, 3).lowercased()
            return code.allSatisfy { $0.isASCII && $0.isLetter } ? code : nil
        }
        let codec = codecName(coding)
        switch kind {
        case .video:
            let value = length > 1 ? try data.u8(attributes + 1) : 0
            return BDMVTrackInfo(
                kind: .video, pid: pid, codingType: coding, codec: codec, languageCode: nil,
                format: videoFormats[value >> 4], frameRate: frameRates[value & 0x0F]
            )
        case .audio:
            let value = length > 1 ? try data.u8(attributes + 1) : 0
            return BDMVTrackInfo(
                kind: .audio, pid: pid, codingType: coding, codec: codec, languageCode: try language(at: 2),
                format: audioFormats[value >> 4], sampleRate: sampleRates[value & 0x0F]
            )
        case .subtitle:
            return BDMVTrackInfo(
                kind: .subtitle, pid: pid, codingType: coding, codec: codec,
                languageCode: try language(at: coding == 0x92 ? 2 : 1)
            )
        }
    }

    static func codecName(_ coding: Int) -> String {
        switch coding {
        case 0x01, 0x02: "mpeg2video"
        case 0x1B, 0x20: "h264"
        case 0x24: "hevc"
        case 0xEA: "vc1"
        case 0x80: "pcm_bluray"
        case 0x81: "ac3"
        case 0x84, 0xA1: "eac3"
        case 0x82, 0x85, 0x86, 0xA2: "dts"
        case 0x83: "truehd"
        case 0x90: "hdmv_pgs_subtitle"
        case 0x92: "hdmv_text_subtitle"
        default: String(format: "0x%02X", coding)
        }
    }

    private static let videoFormats = [1: "480i", 2: "576i", 3: "480p", 4: "1080i", 5: "720p", 6: "1080p", 7: "576p", 8: "2160p"]
    private static let frameRates = [1: "23.976", 2: "24", 3: "25", 4: "29.97", 6: "50", 7: "59.94"]
    private static let audioFormats = [1: "mono", 3: "stereo", 6: "multichannel", 12: "stereo and multichannel"]
    private static let sampleRates = [1: 48_000, 4: 96_000, 5: 192_000, 12: 192_000, 14: 96_000]

    func playlist(id: Int, fileURL: URL, layout: BDMVLayout) -> BDMVPlaylistInfo {
        let ticks = Rational(1, 90_000)
        var offsets: [Int64] = []
        var total: Int64 = 0
        var playItems: [BDMVPlayItemInfo] = []
        for (index, item) in items.enumerated() {
            let duration = max(0, Int64(item.outTime) - Int64(item.inTime)) * 2
            offsets.append(total)
            playItems.append(BDMVPlayItemInfo(
                index: index, clipID: item.clipIDs[0], angleClipIDs: item.clipIDs,
                inTime: item.inTime, outTime: item.outTime,
                startTime: RationalTime(rawPTS: total, timebase: ticks),
                duration: RationalTime(rawPTS: duration, timebase: ticks),
                connectionCondition: item.connectionCondition, isMultiAngle: item.isMultiAngle,
                angleClipURLs: item.clipIDs.map(layout.clipURL),
                clipStartTimes: zip(item.clipIDs, item.stcIDs).map { layout.clipStartTime($0, stcID: $1) }
            ))
            total += duration
        }
        var starts: [(item: Int, time: Int64)] = []
        var seen: Set<Int64> = []
        for mark in marks where mark.playItem < items.count {
            let item = items[mark.playItem]
            let time = offsets[mark.playItem] + max(0, Int64(mark.time) - Int64(item.inTime)) * 2
            if time < max(total, 1), seen.insert(time).inserted { starts.append((mark.playItem, time)) }
        }
        starts.sort { $0.time < $1.time }
        if starts.isEmpty { starts = [(0, 0)] }
        let chapters = starts.enumerated().map { index, start in
            let end = index + 1 < starts.count ? starts[index + 1].time : total
            return BDMVChapterInfo(
                index: index + 1, playItemIndex: start.item,
                startTime: RationalTime(rawPTS: start.time, timebase: ticks),
                duration: RationalTime(rawPTS: max(0, end - start.time), timebase: ticks)
            )
        }
        return BDMVPlaylistInfo(
            playlistID: id, fileURL: fileURL,
            duration: RationalTime(rawPTS: total, timebase: ticks),
            playItems: playItems,
            angleCount: max(1, items.map(\.clipIDs.count).max() ?? 1),
            chapters: chapters,
            videoTracks: tracks.filter { $0.kind == .video },
            audioTracks: tracks.filter { $0.kind == .audio },
            subtitleTracks: tracks.filter { $0.kind == .subtitle }
        )
    }
}

/// `.clpi` SequenceInfo: the first STC sequence's presentation start time.
enum CLPIParser {
    static func firstPresentationTime(_ data: BDMVBytes) -> Int64? {
        guard (try? data.ascii(0, 4)) == "HDMV", let start = try? data.u32(8), start >= 40,
              let program = try? data.u32(12) else { return nil }
        let sequenceInfo = Int(start)
        // length (4), reserved (1), ATC count (1); per ATC: SPN start (4), STC count (1), offset (1);
        // per STC: PCR PID (2), SPN start (4), presentation start (4), presentation end (4).
        guard let length = try? data.u32(sequenceInfo), Int(length) <= data.count - sequenceInfo - 4, length >= 22,
              program == 0 || sequenceInfo + 4 + Int(length) <= Int(program),
              let atcCount = try? data.u8(sequenceInfo + 5), atcCount > 0,
              let stcCount = try? data.u8(sequenceInfo + 10), stcCount > 0,
              8 + stcCount * 14 <= Int(length), (try? data.u8(sequenceInfo + 11)) == 0,
              let time = try? data.u32(sequenceInfo + 12 + 6) else { return nil }
        return Int64(time) * 2
    }
}

/// AACS leaves copy permission bits in each TP_extra_header; BD+ and broadcast scrambling set
/// the TS scrambling control of payload packets. Decrypted clips clear both.
enum BDMVClipProbe {
    static func isScrambled(_ bytes: [UInt8]) -> Bool {
        let size = 192
        guard bytes.count >= size, bytes[4] == 0x47 else { return false }
        var offset = 0
        while offset + size <= bytes.count {
            if bytes[offset] & 0xC0 != 0 { return true }
            if bytes[offset + 4] == 0x47 {
                let header = bytes[offset + 7]
                let hasPayload = header & 0x10 != 0
                if hasPayload, header & 0xC0 != 0 { return true }
            }
            offset += size
        }
        return false
    }
}
