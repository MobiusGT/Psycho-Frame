import Foundation
import Synchronization

extension DVDFolderResolver {
    /// Resolves one ordinary file, a disc, or a selection of sibling DVD files.
    @concurrent
    public static func resolve(_ urls: [URL], dvdCSSLibraryPath: URL? = nil) async throws -> ResolvedMediaSelection {
        try Task.checkCancellation()
        guard let first = urls.first, urls.allSatisfy(\.isFileURL) else {
            throw PsychoFrameError.invalidDVDFolder("Select local files or a DVD folder.")
        }
        let ext = first.pathExtension.lowercased()
        if urls.count == 1, try ext == "iso" || first.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
            return try await disc(at: first, css: dvdCSSLibraryPath)
        }
        let file = ResolvedMediaSelection(source: .file(first), catalog: nil, preferredTitleSetNumber: nil, staging: nil)
        if urls.count == 1, !["ifo", "bup", "vob"].contains(ext) { return file }

        let parent = first.deletingLastPathComponent().standardizedFileURL
        var sets = Set<Int>()
        for url in urls {
            let name = url.lastPathComponent.uppercased()
            guard url.deletingLastPathComponent().standardizedFileURL == parent else {
                throw PsychoFrameError.invalidDVDFolder("Select files from one disc.")
            }
            if ["VIDEO_TS.IFO", "VIDEO_TS.BUP", "VIDEO_TS.VOB"].contains(name) { continue }
            guard let match = name.wholeMatch(of: /VTS_([0-9]{2})_(?:0\.(?:IFO|BUP)|[0-9]\.VOB)/),
                  let number = Int(match.1), number > 0 else {
                if urls.count == 1, ext == "vob" { return file }
                throw PsychoFrameError.invalidDVDFolder("Expected paired VTS files.")
            }
            sets.insert(number)
        }
        let siblings = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        let byName = Dictionary(siblings.map { ($0.lastPathComponent.uppercased(), $0) },
                                uniquingKeysWith: { first, _ in first })
        let preferred = sets.count == 1 ? sets.first : nil
        if byName["VIDEO_TS.IFO"] != nil {
            return try await disc(at: parent, preferred: preferred, css: dvdCSSLibraryPath)
        }
        guard let preferred else {
            if urls.count == 1, ext == "vob" { return file }
            throw PsychoFrameError.invalidDVDFolder("Select a single title set when VIDEO_TS.IFO is missing.")
        }
        let prefix = String(format: "VTS_%02d_", preferred)
        guard let ifo = byName[prefix + "0.IFO"] ?? byName[prefix + "0.BUP"] else {
            if urls.count == 1, ext == "vob" { return file }
            throw PsychoFrameError.invalidDVDFolder("Missing title set IFO or backup.")
        }
        guard PsychoFrame.buildFlavor == .gpl else { throw PsychoFrameError.dvdUnsupportedInBuildFlavor }
        try Task.checkCancellation()
        let staging = try DVDStaging(ifo: ifo, prefix: prefix, siblings: byName)
        return try await disc(at: staging.root, preferred: 1, staging: staging, css: dvdCSSLibraryPath)
    }

    private static func disc(at url: URL, preferred: Int? = nil, staging: DVDStaging? = nil,
                             css: URL?) async throws -> ResolvedMediaSelection {
        let catalog = try await PsychoFrameTools.catalogDVD(at: url, dvdCSSLibraryPath: css)
        try Task.checkCancellation()
        let matches = catalog.titles.filter { !$0.isStub && $0.titleSetNumber == preferred }
        guard let title = matches.max(by: { $0.duration.milliseconds < $1.duration.milliseconds }) ?? catalog.mainTitle else {
            throw PsychoFrameError.dvdReadFailed("No playable DVD title.")
        }
        return ResolvedMediaSelection(source: .dvdTitle(folderURL: catalog.rootURL, titleIndex: title.id),
                                      catalog: catalog, preferredTitleSetNumber: preferred, staging: staging)
    }
}

/// A pending selection owns the directory until adopted. Overlapping controller
/// replacements share it, including when the host keeps the selection for a picker.
final class DVDStaging: Sendable {
    let root = URL.temporaryDirectory.appending(path: "PsychoFrame-DVD-\(UUID())", directoryHint: .isDirectory)
    private let users = Mutex(0)

    init(ifo: URL, prefix: String, siblings: [String: URL]) throws {
        let manager = FileManager.default
        let folder = root.appending(path: "VIDEO_TS", directoryHint: .isDirectory)
        let managerIFO = try VirtualVideoManager.make(from: ifo)
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            func link(_ suffix: String, to target: URL) throws {
                try manager.createSymbolicLink(at: folder.appending(path: "VTS_01_" + suffix), withDestinationURL: target)
            }
            try link("0.IFO", to: ifo)
            try link("0.BUP", to: siblings[prefix + "0.BUP"] ?? ifo)
            let parts = (0...9).filter { siblings[prefix + "\($0).VOB"] != nil }
            guard let last = parts.last, last >= 1, (1...last).allSatisfy(parts.contains) else {
                throw PsychoFrameError.invalidDVDFolder("Missing or noncontiguous title VOB files.")
            }
            for part in parts {
                let name = "\(part).VOB"
                if let target = siblings[prefix + name] { try link(name, to: target) }
            }
            for name in ["VIDEO_TS.IFO", "VIDEO_TS.BUP"] {
                try managerIFO.write(to: folder.appending(path: name))
            }
        } catch {
            try? manager.removeItem(at: root)
            throw error
        }
    }

    func acquire() throws {
        try users.withLock {
            guard $0 >= 0 else { throw PsychoFrameError.invalidDVDFolder("Reopen the original title set.") }
            $0 += 1
        }
    }

    func release() {
        let remove = users.withLock { count in
            count -= 1
            if count == 0 { count = -1 }
            return count < 0
        }
        if remove { try? FileManager.default.removeItem(at: root) }
    }

    deinit {
        if users.withLock({ $0 >= 0 }) { try? FileManager.default.removeItem(at: root) }
    }
}

/// Build the three VMG sectors from the VTS header and chapter table alone.
/// All navigation packs, PGCs, palettes and split VOB sector offsets stay intact.
private enum VirtualVideoManager {
    static func make(from url: URL) throws -> Data {
        let invalid = PsychoFrameError.invalidDVDFolder("Invalid VTS header or chapter table.")
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let sector = 2_048
        func read(_ size: Int) throws -> Data {
            guard let data = try file.read(upToCount: size), data.count == size else { throw invalid }
            return data
        }
        func uint32(_ data: Data, _ offset: Int) -> Int {
            data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        let header = try read(sector)
        guard header.starts(with: "DVDVIDEO-VTS".utf8) else { throw invalid }
        let ptt = uint32(header, 0xC8)
        guard ptt > 0, ptt <= uint32(header, 0x1C) else { throw invalid }
        try file.seek(toOffset: UInt64(ptt * sector))
        let table = try read(8)
        let count = Int(table[0]) * 256 + Int(table[1])
        let size = uint32(table, 4) + 1
        guard (1...99).contains(count), size >= 8 + count * 4,
              UInt64(ptt * sector + size) <= (try file.seekToEnd()) else { throw invalid }
        try file.seek(toOffset: UInt64(ptt * sector + 8))
        let offsets = try read(count * 4)

        var data = Data(count: sector * 3)
        func put(_ offset: Int, _ value: Int, bytes: Int = 4) {
            for i in 0..<bytes { data[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * (bytes - 1 - i))) }
        }
        data.replaceSubrange(0..<12, with: "DVDVIDEO-VMG".utf8)
        put(0x0C, 5)
        put(0x1C, 2)
        data[0x21] = 0x11
        put(0x26, 1, bytes: 2)
        put(0x28, 1, bytes: 2)
        data[0x2A] = 1
        put(0x3E, 1, bytes: 2)
        put(0x80, sector - 1)
        put(0x84, 0x400)
        put(0xC4, 1)
        put(0xD0, 2)
        // First-play PGC with one pre-command, JumpTT 1.
        put(0x400 + 228, 236, bytes: 2)
        let command = 0x400 + 236
        put(command, 1, bytes: 2)
        put(command + 6, 15, bytes: 2)
        put(command + 8, 0x30020000)
        put(command + 12, 0x00010000)

        put(sector, count, bytes: 2)
        put(sector + 4, 7 + count * 12)
        for i in 0..<count {
            let start = uint32(offsets, i * 4)
            let end = i + 1 < count ? uint32(offsets, (i + 1) * 4) : size
            let chapters = (end - start) / 4
            guard start >= 8 + count * 4, end <= size, (end - start).isMultiple(of: 4),
                  (1...999).contains(chapters) else { throw invalid }
            let entry = sector + 8 + i * 12
            data[entry] = 0x3C
            data[entry + 1] = 1
            put(entry + 2, chapters, bytes: 2)
            data[entry + 6] = 1
            data[entry + 7] = UInt8(i + 1)
            put(entry + 8, 6)
        }
        // One VTS_ATRT record, including the original video, audio and subpicture attributes.
        let attributes = sector * 2
        put(attributes, 1, bytes: 2)
        put(attributes + 4, 12 + 542 - 1)
        put(attributes + 8, 12)
        put(attributes + 12, 541)
        let title = attributes + 12 + 264
        data.replaceSubrange(title..<(title + 278), with: header[0x200..<(0x200 + 278)])
        return data
    }
}
