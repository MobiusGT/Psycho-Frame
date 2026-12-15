import Foundation
import Synchronization

extension DVDFolderResolver {
    /// Resolves one ordinary file, a DVD or Blu-ray disc, or a selection of sibling DVD files.
    /// A Blu-ray root, `BDMV` folder or `.mpls` file resolves to a playlist with its catalog.
    @concurrent
    public static func resolve(_ urls: [URL], dvdCSSLibraryPath: URL? = nil) async throws -> ResolvedMediaSelection {
        try Task.checkCancellation()
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else {
            throw PsychoFrameError.invalidDVDFolder("Select local files or a DVD folder.")
        }

        // Normalize file-reference URLs (e.g. Finder drops) and remove duplicates in order.
        var seen: Set<URL> = []
        var normalized: [URL] = []
        normalized.reserveCapacity(urls.count)
        for url in urls {
            let canonical = canonicalFileURL(url)
            if seen.insert(canonical).inserted {
                normalized.append(canonical)
            }
        }
        // Ignore hidden OS metadata files (such as .DS_Store) when dropped alongside media files.
        let nonHidden = normalized.filter { !$0.lastPathComponent.hasPrefix(".") }
        let effectiveURLs = nonHidden.isEmpty ? normalized : nonHidden

        guard let first = effectiveURLs.first else {
            throw PsychoFrameError.invalidDVDFolder("Select local files or a DVD folder.")
        }
        let ext = first.pathExtension.lowercased()
        if effectiveURLs.count == 1, let location = BDMVFolderResolver.locate(first) {
            return try BDMVFolderResolver.selection(location)
        }
        if effectiveURLs.count == 1,
           try ext == "iso" || first.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
            if let mixedVideoTS = mixedCaseVideoTSDirectory(forDroppedFolder: first) {
                guard PsychoFrame.buildFlavor == .gpl else { throw PsychoFrameError.dvdUnsupportedInBuildFlavor }
                let byName = directoryFileMap(in: mixedVideoTS)
                let staging = try DVDStaging(discSiblings: byName)
                return try await disc(at: staging.root, staging: staging, css: dvdCSSLibraryPath)
            }
            return try await disc(at: first, css: dvdCSSLibraryPath)
        }
        let file = ResolvedMediaSelection(source: .file(first), catalog: nil, preferredTitleSetNumber: nil, staging: nil)
        if effectiveURLs.count == 1, !["ifo", "bup", "vob"].contains(ext) { return file }

        let parent = first.deletingLastPathComponent().standardizedFileURL
        var sets = Set<Int>()
        for url in effectiveURLs {
            let name = url.lastPathComponent.uppercased()
            guard url.deletingLastPathComponent().standardizedFileURL == parent else {
                throw PsychoFrameError.invalidDVDFolder("Select files from one disc.")
            }
            if ["VIDEO_TS.IFO", "VIDEO_TS.BUP", "VIDEO_TS.VOB"].contains(name) { continue }
            guard let match = name.wholeMatch(of: /VTS_([0-9]{2})_(?:0\.(?:IFO|BUP)|[0-9]\.VOB)/),
                  let number = Int(match.1), number > 0 else {
                if effectiveURLs.count == 1, ext == "vob" { return file }
                throw PsychoFrameError.invalidDVDFolder("Expected paired VTS files.")
            }
            sets.insert(number)
        }

        let byName = directoryFileMap(in: parent, overridingWith: effectiveURLs)

        let preferred = sets.count == 1 ? sets.first : nil

        // Case A: Full disc folder containing VIDEO_TS.IFO (case-insensitive, including video_ts.ifo).
        if byName["VIDEO_TS.IFO"] != nil {
            let needsCanonicalDirectoryStaging = isMixedCaseVideoTSDirectory(parent)
            do {
                if needsCanonicalDirectoryStaging {
                    guard PsychoFrame.buildFlavor == .gpl else { throw PsychoFrameError.dvdUnsupportedInBuildFlavor }
                    let staging = try DVDStaging(discSiblings: byName)
                    return try await disc(at: staging.root, preferred: preferred, staging: staging, css: dvdCSSLibraryPath)
                }
                return try await disc(at: parent, preferred: preferred, css: dvdCSSLibraryPath)
            } catch {
                // If VIDEO_TS.IFO is broken or omits the dropped title set, fall through to Case B when possible.
                guard preferred != nil else { throw error }
            }
        }

        // Case B: Standalone VTS_XX set without a usable VIDEO_TS.IFO.
        guard let preferred else {
            if effectiveURLs.count == 1, ext == "vob" { return file }
            throw PsychoFrameError.invalidDVDFolder("Select a single title set when VIDEO_TS.IFO is missing.")
        }
        let prefix = String(format: "VTS_%02d_", preferred)
        let ifoCandidates = [byName[prefix + "0.IFO"], byName[prefix + "0.BUP"]].compactMap { $0 }
        guard !ifoCandidates.isEmpty else {
            if effectiveURLs.count == 1, ext == "vob" { return file }
            throw PsychoFrameError.invalidDVDFolder("Missing title set IFO or backup.")
        }
        let hasTitleVOB = (1...9).contains { byName[prefix + "\($0).VOB"] != nil }
        if !hasTitleVOB, effectiveURLs.count == 1, ext == "vob" {
            // Standalone menu VOB (e.g. VTS_01_0.VOB) with no title VOBs: open directly as MPEG-PS.
            return file
        }
        guard PsychoFrame.buildFlavor == .gpl else { throw PsychoFrameError.dvdUnsupportedInBuildFlavor }
        try Task.checkCancellation()
        let staging = try DVDStaging(ifoCandidates: ifoCandidates, prefix: prefix, siblings: byName)
        return try await disc(at: staging.root, preferred: 1, staging: staging, css: dvdCSSLibraryPath)
    }

    private static func canonicalFileURL(_ url: URL) -> URL {
        URL(filePath: url.path(percentEncoded: false)).standardizedFileURL
    }

    private static func directoryFileMap(in directory: URL, overridingWith explicitURLs: [URL] = []) -> [String: URL] {
        let siblings = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        var byName: [String: URL] = [:]
        for item in siblings.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let canonical = canonicalFileURL(item)
            let key = canonical.lastPathComponent.uppercased()
            if byName[key] == nil {
                byName[key] = canonical
            }
        }
        // Explicitly dropped files always take precedence over directory scan order on case-sensitive volumes.
        for url in explicitURLs {
            byName[url.lastPathComponent.uppercased()] = url
        }
        return byName
    }

    private static func mixedCaseVideoTSDirectory(forDroppedFolder url: URL) -> URL? {
        guard (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            return nil
        }
        if isMixedCaseVideoTSDirectory(url), directoryFileMap(in: url)["VIDEO_TS.IFO"] != nil {
            return url
        }
        let children = (try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        for child in children where isMixedCaseVideoTSDirectory(child) {
            if (try? child.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               directoryFileMap(in: child)["VIDEO_TS.IFO"] != nil {
                return canonicalFileURL(child)
            }
        }
        return nil
    }

    /// `libdvdread` strips `/video_ts` case-insensitively and then only checks `VIDEO_TS` and
    /// `video_ts`. A mixed-case folder such as `Video_TS` fails on case-sensitive SMB/ZFS volumes
    /// unless staged into a canonical uppercase `VIDEO_TS/` symlink tree.
    private static func isMixedCaseVideoTSDirectory(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.caseInsensitiveCompare("VIDEO_TS") == .orderedSame
            && name != "VIDEO_TS"
            && name != "video_ts"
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

    /// Case B: Stages a standalone `VTS_XX` title set remapped cleanly to `VTS_01_*` with exact
    /// `_0.VOB` (menu) and `_1.VOB`...`_9.VOB` (title) part indices and a synthesized `VIDEO_TS.IFO`.
    init(ifoCandidates: [URL], prefix: String, siblings: [String: URL]) throws {
        let manager = FileManager.default
        let folder = root.appending(path: "VIDEO_TS", directoryHint: .isDirectory)
        var resolvedIFO: URL?
        var resolvedVMG: Data?
        var lastError: Error?
        for candidate in ifoCandidates {
            do {
                resolvedVMG = try VirtualVideoManager.make(from: candidate)
                resolvedIFO = candidate
                break
            } catch {
                lastError = error
            }
        }
        guard let ifo = resolvedIFO, let managerIFO = resolvedVMG else {
            throw lastError ?? PsychoFrameError.invalidDVDFolder("Invalid VTS header or chapter table.")
        }

        // Preserve exact DVD part numbering: _0.VOB is the optional menu domain; _1.._9.VOB are
        // contiguous title domain VOBs. Never shift _0.VOB into _1.VOB.
        let menuVOB = siblings[prefix + "0.VOB"]
        let titleParts = (1...9).filter { siblings[prefix + "\($0).VOB"] != nil }
        guard let lastTitlePart = titleParts.last,
              (1...lastTitlePart).allSatisfy(titleParts.contains) else {
            throw PsychoFrameError.invalidDVDFolder("Missing or noncontiguous title VOB files.")
        }

        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            func link(_ suffix: String, to target: URL) throws {
                try manager.createSymbolicLink(at: folder.appending(path: "VTS_01_" + suffix), withDestinationURL: target)
            }
            try link("0.IFO", to: ifo)
            try link("0.BUP", to: siblings[prefix + "0.BUP"] ?? ifo)
            if let menuVOB {
                try link("0.VOB", to: menuVOB)
            }
            for part in titleParts {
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

    /// Case A fallback: Stages a full disc directory with canonical uppercase `VIDEO_TS/` filenames
    /// (for mixed-case `Video_TS` folders on case-sensitive SMB/ZFS filesystems).
    init(discSiblings: [String: URL]) throws {
        let manager = FileManager.default
        let folder = root.appending(path: "VIDEO_TS", directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            for (upperName, target) in discSiblings.sorted(by: { $0.key < $1.key }) {
                let isVMG = ["VIDEO_TS.IFO", "VIDEO_TS.BUP", "VIDEO_TS.VOB"].contains(upperName)
                let isVTS = upperName.wholeMatch(of: /VTS_[0-9]{2}_(?:0\.(?:IFO|BUP)|[0-9]\.VOB)/) != nil
                guard isVMG || isVTS else { continue }
                try manager.createSymbolicLink(at: folder.appending(path: upperName), withDestinationURL: target)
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
        let fileSize = try file.seekToEnd()
        try file.seek(toOffset: 0)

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
        let vtsiLastSector = uint32(header, 0x1C)
        guard ptt > 0, ptt <= vtsiLastSector, UInt64(ptt) * UInt64(sector) + 8 <= fileSize else { throw invalid }
        let pttByteOffset = UInt64(ptt) * UInt64(sector)
        try file.seek(toOffset: pttByteOffset)
        let table = try read(8)
        let rawCount = Int(table[0]) * 256 + Int(table[1])
        let rawLastByte = uint32(table, 4)
        // Match libdvdread ifoRead_VTS_PTT_SRPT: tolerate E-One discs that leave last_byte == 0.
        let declaredSize = rawLastByte == 0 ? (8 + rawCount * 4) : (rawLastByte + 1)
        let maxAvailable = Int(min(UInt64(Int.max), fileSize - pttByteOffset))
        let size = min(declaredSize, maxAvailable)
        guard (1...99).contains(rawCount), size >= 8 + rawCount * 4 else { throw invalid }
        try file.seek(toOffset: pttByteOffset + 8)
        let offsetsData = try read(rawCount * 4)

        // Parse per-title PTT offsets with libdvdread's tolerance for 0-chapter/stub titles,
        // non-monotonic offsets, and trailing padding bytes found on commercial DVDs.
        var titleStarts: [Int] = []
        titleStarts.reserveCapacity(rawCount)
        for i in 0..<rawCount {
            let start = uint32(offsetsData, i * 4)
            guard start >= 8 + rawCount * 4, start <= size else {
                // Truncate at first out-of-bounds offset like libdvdread (ifo_read.c:2481).
                break
            }
            titleStarts.append(start)
        }
        guard !titleStarts.isEmpty else { throw invalid }

        let count = titleStarts.count
        let sortedUniqueStarts = Array(Set(titleStarts)).sorted()
        var titleChapters: [Int] = []
        titleChapters.reserveCapacity(count)
        for i in 0..<count {
            let start = titleStarts[i]
            let end: Int
            if i + 1 < count, titleStarts[i + 1] >= start {
                end = titleStarts[i + 1]
            } else if let nextGreater = sortedUniqueStarts.first(where: { $0 > start }) {
                end = nextGreater
            } else {
                end = size
            }
            let chapters = min(999, max(0, (end - start) / 4))
            titleChapters.append(chapters)
        }

        let firstPlayTitle = (titleChapters.firstIndex(where: { $0 > 0 }) ?? 0) + 1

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
        // First-play PGC with one pre-command, JumpTT firstPlayTitle.
        put(0x400 + 228, 236, bytes: 2)
        let command = 0x400 + 236
        put(command, 1, bytes: 2)
        put(command + 6, 15, bytes: 2)
        put(command + 8, 0x30020000)
        put(command + 12, firstPlayTitle << 16)

        put(sector, count, bytes: 2)
        put(sector + 4, 7 + count * 12)
        for i in 0..<count {
            let entry = sector + 8 + i * 12
            data[entry] = 0x3C
            data[entry + 1] = 1
            put(entry + 2, titleChapters[i], bytes: 2)
            data[entry + 6] = 1
            data[entry + 7] = UInt8(i + 1)
            put(entry + 8, 6)
        }
        // One VTS_ATRT record, preserving category plus both menu (vtsm) and title (vtstt) attributes.
        let attributes = sector * 2
        put(attributes, 1, bytes: 2)
        put(attributes + 4, 12 + 542 - 1)
        put(attributes + 8, 12)
        put(attributes + 12, 541)
        data.replaceSubrange((attributes + 12 + 4)..<(attributes + 12 + 8), with: header[0x22..<0x26])
        data.replaceSubrange((attributes + 12 + 8)..<(attributes + 12 + 264), with: header[0x100..<0x200])
        let title = attributes + 12 + 264
        data.replaceSubrange(title..<(title + 278), with: header[0x200..<(0x200 + 278)])
        return data
    }
}
