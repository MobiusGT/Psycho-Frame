import CoreGraphics
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

/// Resolved canonical paths for a DVD-Video folder or image.
struct ResolvedDVDFolder: Sendable, Hashable {
    let rootURL: URL
    let videoTSURL: URL
    /// Directory or image URL passed to `libdvdread` and FFmpeg's `dvdvideo` demuxer.
    let openPathURL: URL
}

/// Validated FFmpeg `dvdvideo` open parameters derived from `libdvdread` cataloging.
struct DVDTitleOpenSpec: Sendable, Hashable {
    let resolvedFolder: ResolvedDVDFolder
    let inputFormat: InputFormatOptions
    let titleInfo: DVDTitleInfo
}

/// Resolves a DVD-Video UDF image or one of three folder layouts:
/// 1. Disc root containing `VIDEO_TS/` (or `video_ts/`).
/// 2. The `VIDEO_TS/` folder itself.
/// 3. A flat folder directly containing `VIDEO_TS.IFO` and `.VOB` files.
public enum DVDFolderResolver {
    static func resolve(_ folderURL: URL) throws -> ResolvedDVDFolder {
        guard folderURL.isFileURL else {
            throw PsychoFrameError.invalidDVDFolder("A local file URL is required.")
        }
        let url = folderURL.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory) else {
            throw PsychoFrameError.invalidDVDFolder("DVD source does not exist.")
        }
        if !isDirectory.boolValue {
            guard url.pathExtension.lowercased() == "iso",
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  hasUDFAnchor(url) else {
                throw PsychoFrameError.invalidDVDFolder("Expected a DVD-Video folder or UDF .iso image.")
            }
            return ResolvedDVDFolder(rootURL: url, videoTSURL: url, openPathURL: url)
        }
        let standardized = normalizeDirectoryURL(url)

        // Layout 1: Disc root containing a VIDEO_TS subdirectory with VIDEO_TS.IFO.
        if let childVideoTS = findChild(namedCaseInsensitive: "VIDEO_TS", in: standardized, expectDirectory: true),
           findChild(namedCaseInsensitive: "VIDEO_TS.IFO", in: childVideoTS, expectDirectory: false) != nil {
            let cleanVideoTS = normalizeDirectoryURL(childVideoTS)
            return ResolvedDVDFolder(
                rootURL: standardized,
                videoTSURL: cleanVideoTS,
                openPathURL: pathURLWithoutTrailingSlash(standardized)
            )
        }

        // Layout 2 & 3: Folder directly contains VIDEO_TS.IFO.
        if findChild(namedCaseInsensitive: "VIDEO_TS.IFO", in: standardized, expectDirectory: false) != nil {
            let isNamedVideoTS = standardized.lastPathComponent.caseInsensitiveCompare("VIDEO_TS") == .orderedSame
            let root = isNamedVideoTS
                ? normalizeDirectoryURL(standardized.deletingLastPathComponent())
                : standardized
            return ResolvedDVDFolder(
                rootURL: root,
                videoTSURL: standardized,
                openPathURL: pathURLWithoutTrailingSlash(root)
            )
        }

        throw PsychoFrameError.invalidDVDFolder("No VIDEO_TS.IFO found in '\(standardized.path(percentEncoded: false))'.")
    }

    // libdvdread starts at the primary UDF anchor. Reject unrelated files with a
    // single bounded read before invoking native volume and IFO discovery.
    private static func hasUDFAnchor(_ url: URL) -> Bool {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            try file.seek(toOffset: 256 * 2_048)
            return try file.read(upToCount: 2) == Data([2, 0])
        } catch {
            return false
        }
    }

    private static func findChild(namedCaseInsensitive target: String, in directory: URL, expectDirectory: Bool) -> URL? {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for item in items where item.lastPathComponent.caseInsensitiveCompare(target) == .orderedSame {
            let values = try? item.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey])
            if (values?.isDirectory ?? false) == expectDirectory {
                return item
            }
        }
        return nil
    }

    private static func normalizeDirectoryURL(_ url: URL) -> URL {
        let rawPath = url.standardizedFileURL.path(percentEncoded: false)
        var trimmed = rawPath
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return URL(filePath: trimmed, directoryHint: .isDirectory)
    }

    static func pathURLWithoutTrailingSlash(_ url: URL) -> URL {
        let rawPath = url.standardizedFileURL.path(percentEncoded: false)
        var trimmed = rawPath
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return URL(filePath: trimmed, directoryHint: .notDirectory)
    }
}

/// Build-flavor isolation seam (Option C readiness):
/// - On `.gpl` builds, `GPLDVDSourceProvider` backs cataloging, playback, probing, and export via
///   `libdvdread` + FFmpeg `dvdvideo`.
/// - On `.lgpl` builds, `LGPLDVDSourceProvider` fails cleanly with
///   `PsychoFrameError.dvdUnsupportedInBuildFlavor` without touching GPL symbols.
protocol DVDSourceProvider: Sendable {
    func probeDVDCSSLibrary(at customPath: URL?) -> DVDCSSStatus

    func catalogDVD(at folderURL: URL, dvdCSSLibraryPath: URL?) throws -> DVDCatalog

    func prepareTitleOpen(
        folderURL: URL,
        titleIndex: Int,
        angle: Int,
        chapterRange: ClosedRange<Int>?,
        preindex: Bool,
        trim: Bool,
        dvdCSSLibraryPath: URL?
    ) throws -> DVDTitleOpenSpec

    func exportTitleLossless(
        from folderURL: URL,
        titleIndex: Int,
        angle: Int,
        chapterRange: ClosedRange<Int>?,
        to destinationURL: URL,
        dvdCSSLibraryPath: URL?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws
}

enum DVDProviderRegistry {
    static func provider(for flavor: PsychoFrameBuildFlavor = PsychoFrame.buildFlavor) -> any DVDSourceProvider {
        switch flavor {
        case .gpl:
            GPLDVDSourceProvider()
        case .lgpl:
            LGPLDVDSourceProvider()
        }
    }
}

/// LGPL build-flavor provider: fails cleanly with `PsychoFrameError.dvdUnsupportedInBuildFlavor`.
struct LGPLDVDSourceProvider: DVDSourceProvider {
    func probeDVDCSSLibrary(at customPath: URL?) -> DVDCSSStatus {
        _ = customPath
        return DVDCSSStatus(available: false, libraryURL: nil)
    }

    func catalogDVD(at folderURL: URL, dvdCSSLibraryPath: URL?) throws -> DVDCatalog {
        _ = (folderURL, dvdCSSLibraryPath)
        throw PsychoFrameError.dvdUnsupportedInBuildFlavor
    }

    func prepareTitleOpen(
        folderURL: URL,
        titleIndex: Int,
        angle: Int,
        chapterRange: ClosedRange<Int>?,
        preindex: Bool,
        trim: Bool,
        dvdCSSLibraryPath: URL?
    ) throws -> DVDTitleOpenSpec {
        _ = (folderURL, titleIndex, angle, chapterRange, preindex, trim, dvdCSSLibraryPath)
        throw PsychoFrameError.dvdUnsupportedInBuildFlavor
    }

    func exportTitleLossless(
        from folderURL: URL,
        titleIndex: Int,
        angle: Int,
        chapterRange: ClosedRange<Int>?,
        to destinationURL: URL,
        dvdCSSLibraryPath: URL?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        _ = (folderURL, titleIndex, angle, chapterRange, destinationURL, dvdCSSLibraryPath, progress)
        throw PsychoFrameError.dvdUnsupportedInBuildFlavor
    }
}

/// GPL build-flavor provider backed by statically linked `libdvdread` and FFmpeg `dvdvideo`.
struct GPLDVDSourceProvider: DVDSourceProvider {
    private static let dvdTimebase = Rational(1, 90_000)

    func probeDVDCSSLibrary(at customPath: URL?) -> DVDCSSStatus {
        var resolvedBuffer = [CChar](repeating: 0, count: 1_024)
        let found: Int32
        if let customPath {
            guard customPath.isFileURL else { return DVDCSSStatus(available: false, libraryURL: nil) }
            found = customPath.path(percentEncoded: false).withCString { cPath in
                resolvedBuffer.withUnsafeMutableBufferPointer { buf in
                    psychoframe_dvd_probe_css_library(cPath, buf.baseAddress, buf.count)
                }
            }
        } else {
            found = resolvedBuffer.withUnsafeMutableBufferPointer { buf in
                psychoframe_dvd_probe_css_library(nil, buf.baseAddress, buf.count)
            }
        }
        guard found == 1 else {
            return DVDCSSStatus(available: false, libraryURL: nil)
        }
        let pathText = resolvedBuffer.withUnsafeBufferPointer { buf -> String in
            guard let base = buf.baseAddress else { return "" }
            return String(cString: base)
        }
        let resolvedURL: URL? = pathText.hasPrefix("/") ? URL(filePath: pathText) : nil
        return DVDCSSStatus(available: true, libraryURL: resolvedURL)
    }

    func catalogDVD(at folderURL: URL, dvdCSSLibraryPath: URL?) throws -> DVDCatalog {
        guard PsychoFrame.buildFlavor == .gpl else {
            throw PsychoFrameError.dvdUnsupportedInBuildFlavor
        }
        let resolved = try DVDFolderResolver.resolve(folderURL)
        let cssStatus = probeDVDCSSLibrary(at: dvdCSSLibraryPath)

        var raw = psychoframe_dvd_catalog_t()
        let status = resolved.openPathURL.path(percentEncoded: false).withCString { cPath in
            psychoframe_dvd_catalog_read(cPath, &raw)
        }
        defer { psychoframe_dvd_catalog_free(&raw) }

        if status == -ENOTSUP {
            throw PsychoFrameError.dvdUnsupportedInBuildFlavor
        }
        try Task.checkCancellation()
        if status != 0 || raw.title_count <= 0 {
            throw PsychoFrameError.invalidDVDFolder(
                "Unable to parse VIDEO_TS.IFO in '\(resolved.videoTSURL.path(percentEncoded: false))' (errno \(-status))."
            )
        }

        let volumeID = cStringFromTuple(raw.volume_id)
        let discID = cStringFromTuple(raw.disc_id)
        let titleCount = Int(max(0, raw.title_count))
        var titles: [DVDTitleInfo] = []
        titles.reserveCapacity(titleCount)

        if let rawTitles = raw.titles, titleCount > 0 {
            for index in 0..<titleCount {
                titles.append(convertTitle(rawTitles[index]))
            }
        }

        return DVDCatalog(
            rootURL: resolved.rootURL,
            videoTSURL: resolved.videoTSURL,
            volumeIdentifier: volumeID,
            discID: discID,
            dvdCSSAvailable: cssStatus.available,
            dvdCSSLibraryPath: cssStatus.libraryURL,
            titles: titles
        )
    }

    func prepareTitleOpen(
        folderURL: URL,
        titleIndex: Int,
        angle: Int,
        chapterRange: ClosedRange<Int>?,
        preindex: Bool = false,
        trim: Bool,
        dvdCSSLibraryPath: URL?
    ) throws -> DVDTitleOpenSpec {
        guard PsychoFrame.buildFlavor == .gpl else {
            throw PsychoFrameError.dvdUnsupportedInBuildFlavor
        }
        let catalog = try catalogDVD(at: folderURL, dvdCSSLibraryPath: dvdCSSLibraryPath)
        return try Self.titleOpenSpec(catalog, titleIndex: titleIndex, angle: angle,
                                      chapterRange: chapterRange, preindex: preindex, trim: trim)
    }

    static func titleOpenSpec(
        _ catalog: DVDCatalog, titleIndex: Int, angle: Int,
        chapterRange: ClosedRange<Int>? = nil, preindex: Bool = false, trim: Bool = true
    ) throws -> DVDTitleOpenSpec {
        let resolved = ResolvedDVDFolder(
            rootURL: catalog.rootURL, videoTSURL: catalog.videoTSURL,
            openPathURL: DVDFolderResolver.pathURLWithoutTrailingSlash(catalog.rootURL)
        )
        guard titleIndex >= 1, titleIndex <= catalog.titles.count else {
            throw PsychoFrameError.dvdTitleOutOfRange(requested: titleIndex, available: catalog.titles.count)
        }
        let titleInfo = catalog.titles[titleIndex - 1]
        guard angle >= 1, angle <= titleInfo.angleCount else {
            throw PsychoFrameError.dvdAngleOutOfRange(requested: angle, available: titleInfo.angleCount)
        }
        if titleInfo.isCSSEncrypted, !catalog.dvdCSSAvailable {
            throw PsychoFrameError.dvdEncryptedRequiresCSS(
                "Title \(titleIndex) in '\(resolved.videoTSURL.lastPathComponent)' is CSS-scrambled and no user-installed libdvdcss was found."
            )
        }
        if titleInfo.isStub {
            throw PsychoFrameError.dvdReadFailed("Title \(titleIndex) is an empty or sub-second stub title.")
        }

        var options: [String: String] = [
            "title": String(titleIndex),
            "angle": String(angle),
            "menu": "0",
            "trim": trim ? "1" : "0",
        ]

        let effectiveChapters: Int
        if let chapterRange {
            guard chapterRange.lowerBound >= 1, chapterRange.upperBound <= titleInfo.chapters.count else {
                throw PsychoFrameError.dvdChapterRangeInvalid(
                    requested: chapterRange,
                    available: titleInfo.chapters.count
                )
            }
            options["chapter_start"] = String(chapterRange.lowerBound)
            options["chapter_end"] = String(chapterRange.upperBound)
            effectiveChapters = chapterRange.upperBound - chapterRange.lowerBound + 1
        } else {
            effectiveChapters = titleInfo.chapters.count
        }

        // FFmpeg's dvdvideo_chapters_setup_preindex skips setting s->duration when a title or
        // slice has only 1 program/chapter, which breaks duration reporting and seeking. Use
        // the two-pass index only for explicit multi-chapter export.
        options["preindex"] = (preindex && effectiveChapters > 1) ? "1" : "0"

        return DVDTitleOpenSpec(
            resolvedFolder: resolved,
            inputFormat: InputFormatOptions(formatName: "dvdvideo", options: options),
            titleInfo: titleInfo
        )
    }

    func exportTitleLossless(
        from folderURL: URL,
        titleIndex: Int,
        angle: Int,
        chapterRange: ClosedRange<Int>?,
        to destinationURL: URL,
        dvdCSSLibraryPath: URL?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        try await DVDTitleExporter.export(
            provider: self,
            from: folderURL,
            titleIndex: titleIndex,
            angle: angle,
            chapterRange: chapterRange,
            to: destinationURL,
            dvdCSSLibraryPath: dvdCSSLibraryPath,
            progress: progress
        )
    }

    // MARK: - C Struct Conversion

    private func convertTitle(_ raw: psychoframe_dvd_title_t) -> DVDTitleInfo {
        let standard: DVDVideoStandard = raw.video_standard == 1 ? .pal : .ntsc
        let frameRate = Rational(raw.fps_num, raw.fps_den)
        let aspect = Rational(raw.aspect_num, raw.aspect_den)
        let duration = RationalTime(rawPTS: max(0, raw.duration_ticks_90k), timebase: Self.dvdTimebase)
        let codedSize = CGSize(width: Int(raw.coded_width), height: Int(raw.coded_height))

        var chapters: [DVDChapterInfo] = []
        let chapterCount = Int(max(0, raw.chapter_count))
        if let ptr = raw.chapters, chapterCount > 0 {
            chapters.reserveCapacity(chapterCount)
            for idx in 0..<chapterCount {
                let item = ptr[idx]
                chapters.append(DVDChapterInfo(
                    index: Int(item.chapter_index),
                    startTime: RationalTime(rawPTS: max(0, item.start_ticks_90k), timebase: Self.dvdTimebase),
                    duration: RationalTime(rawPTS: max(0, item.duration_ticks_90k), timebase: Self.dvdTimebase)
                ))
            }
        }

        var audioTracks: [DVDTrackInfo] = []
        let audioCount = Int(max(0, raw.audio_track_count))
        if let ptr = raw.audio_tracks, audioCount > 0 {
            audioTracks.reserveCapacity(audioCount)
            for idx in 0..<audioCount {
                let item = ptr[idx]
                audioTracks.append(DVDTrackInfo(
                    streamIndex: Int(item.track_index),
                    streamID: Int(item.stream_id),
                    codec: Self.audioCodecName(for: item.audio_format),
                    languageCode: cStringFromTuple(item.lang_code),
                    channelCount: Int(item.channels),
                    sampleRate: Int(item.sample_rate),
                    isForced: false
                ))
            }
        }

        var subtitleTracks: [DVDTrackInfo] = []
        let subpCount = Int(max(0, raw.subtitle_track_count))
        if let ptr = raw.subtitle_tracks, subpCount > 0 {
            subtitleTracks.reserveCapacity(subpCount)
            for idx in 0..<subpCount {
                let item = ptr[idx]
                subtitleTracks.append(DVDTrackInfo(
                    streamIndex: Int(item.track_index),
                    streamID: Int(item.stream_id),
                    codec: "dvd_subtitle",
                    languageCode: cStringFromTuple(item.lang_code),
                    channelCount: nil,
                    sampleRate: nil,
                    isForced: item.is_forced != 0
                ))
            }
        }

        return DVDTitleInfo(
            titleIndex: Int(raw.title_index),
            titleSetNumber: Int(raw.title_set_nr),
            vtsTitleNumber: Int(raw.vts_ttn),
            pgcNumber: Int(raw.pgcn),
            duration: duration,
            frameRate: frameRate,
            videoStandard: standard,
            codedSize: codedSize,
            aspectRatio: aspect,
            angleCount: max(1, Int(raw.angle_count)),
            chapters: chapters,
            audioTracks: audioTracks,
            subtitleTracks: subtitleTracks,
            isStub: raw.is_stub != 0,
            isCSSEncrypted: raw.is_css_encrypted != 0
        )
    }

    private static func audioCodecName(for format: Int32) -> String {
        switch format {
        case 0: "ac3"
        case 2: "mp1"
        case 3: "mp2"
        case 4: "pcm_dvd"
        case 6: "dts"
        default: "unknown"
        }
    }

    private func cStringFromTuple<T>(_ tuple: T) -> String? {
        let value = withUnsafeBytes(of: tuple) { raw -> String in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        return value.isEmpty ? nil : value
    }
}

// MARK: - Public PsychoFrameTools DVD Entry Points

extension PsychoFrameTools {
    /// Checks whether a user-installed `libdvdcss` dynamic library is loadable at runtime without
    /// bundling or downloading decryption libraries.
    public static func probeDVDCSSLibrary(at customPath: URL? = nil) -> DVDCSSStatus {
        DVDProviderRegistry.provider().probeDVDCSSLibrary(at: customPath)
    }

    /// Enumerates all titles, chapters, video parameters, audio tracks, and subtitle tracks in a
    /// DVD-Video UDF .iso image, disc root, VIDEO_TS directory or flat IFO/VOB folder.
    @concurrent
    public static func catalogDVD(
        at folderURL: URL,
        dvdCSSLibraryPath: URL? = nil
    ) async throws -> DVDCatalog {
        try Task.checkCancellation()
        return try DVDProviderRegistry.provider().catalogDVD(
            at: folderURL,
            dvdCSSLibraryPath: dvdCSSLibraryPath
        )
    }
}
