import CoreMedia
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

/// Lossless single-title DVD stream-copy exporter backed by FFmpeg's `dvdvideo` demuxer.
/// Preserves the original MPEG-2 bitstream and RFF flags, all audio streams, VobSub subtitle
/// tracks with IFO 16-color CLUT extradata, and DVD chapter markers with zero re-encoding.
enum DVDTitleExporter {
    @concurrent
    static func export(
        provider: any DVDSourceProvider,
        from folderURL: URL,
        titleIndex: Int,
        angle: Int,
        chapterRange: ClosedRange<Int>?,
        to destinationURL: URL,
        dvdCSSLibraryPath: URL?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        try Task.checkCancellation()
        guard destinationURL.isFileURL, !destinationURL.hasDirectoryPath else {
            throw ClipExportError.invalidDestination("Expected a local destination file URL")
        }
        let ext = destinationURL.pathExtension.lowercased()
        let muxerName = try resolveMuxerName(for: ext)

        let files = FileManager.default
        let destPath = destinationURL.path(percentEncoded: false)
        guard !files.fileExists(atPath: destPath) else {
            throw ClipExportError.destinationExists(destPath)
        }

        let spec = try provider.prepareTitleOpen(
            folderURL: folderURL,
            titleIndex: titleIndex,
            angle: angle,
            chapterRange: chapterRange,
            preindex: true,
            trim: true,
            dvdCSSLibraryPath: dvdCSSLibraryPath
        )

        let folder = destinationURL.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let stage = folder.appending(path: ".dvd-export-\(UUID().uuidString).\(ext)")
        defer { try? files.removeItem(at: stage) }

        progress?(0)
        let interrupt = ReadInterrupt()
        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let reader = try ReelEngine.MediaSource(
                    url: spec.resolvedFolder.openPathURL,
                    interrupt: interrupt,
                    trackLog: false,
                    inputFormat: spec.inputFormat
                )
                try remuxStreamCopy(
                    reader: reader,
                    spec: spec,
                    chapterRange: chapterRange,
                    muxerName: muxerName,
                    to: stage,
                    progress: progress
                )
                try Task.checkCancellation()
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            interrupt.abort()
        }

        try Task.checkCancellation()
        try files.moveItem(at: stage, to: destinationURL)
        progress?(1)
    }

    private static func resolveMuxerName(for ext: String) throws -> String {
        switch ext {
        case "mkv":
            return "matroska"
        case "ts", "m2ts":
            return "mpegts"
        case "mpg", "mpeg", "vob":
            guard av_guess_format("mpeg", nil, nil) != nil else {
                throw ClipExportError.unsupportedFormat(ext)
            }
            return "mpeg"
        default:
            throw ClipExportError.unsupportedFormat(ext)
        }
    }

    private static func remuxStreamCopy(
        reader: ReelEngine.MediaSource,
        spec: DVDTitleOpenSpec,
        chapterRange: ClosedRange<Int>?,
        muxerName: String,
        to stageURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) throws {
        guard let input = reader.formatContext,
              let primaryIndex = reader.videoStreamIndex ?? reader.audioStreamIndex else {
            throw EngineError.noPlayableStream
        }

        // dvdvideo stops at a program chain change. Do not publish a partial title
        // with chapter markers synthesized from the full catalog.
        let requestedChapters = chapterRange?.count ?? spec.titleInfo.chapters.count
        if requestedChapters > 1, Int(input.pointee.nb_chapters) < requestedChapters {
            throw PsychoFrameError.dvdReadFailed("Only \(input.pointee.nb_chapters) of \(requestedChapters) DVD chapters were indexed.")
        }

        var output: UnsafeMutablePointer<AVFormatContext>?
        let path = stageURL.path(percentEncoded: false)
        try FFmpegError.check(
            avformat_alloc_output_context2(&output, nil, muxerName, path),
            "allocate dvd export muxer"
        )
        guard let output else {
            throw ClipExportError.unsupportedFormat(stageURL.pathExtension)
        }
        defer { avformat_free_context(output) }

        try FFmpegError.check(
            av_dict_copy(&output.pointee.metadata, input.pointee.metadata, 0),
            "copy dvd container metadata"
        )

        var streamMap: [Int: Int] = [:]
        for srcIndex in 0..<reader.streamCount {
            guard let src = reader.stream(srcIndex), let par = src.pointee.codecpar else { continue }
            let codecType = par.pointee.codec_type
            guard codecType == AVMEDIA_TYPE_VIDEO
                    || codecType == AVMEDIA_TYPE_AUDIO
                    || codecType == AVMEDIA_TYPE_SUBTITLE else {
                continue
            }
            // MPEG-TS does not carry DVD VobSub streams; preserve them in Matroska and MPEG-PS.
            if muxerName == "mpegts", par.pointee.codec_id == AV_CODEC_ID_DVD_SUBTITLE {
                continue
            }
            guard let dst = avformat_new_stream(output, nil) else {
                throw ClipExportError.exportFailed("Cannot allocate export stream \(srcIndex)")
            }
            try FFmpegError.check(avcodec_parameters_copy(dst.pointee.codecpar, par), "copy dvd codecpar")
            dst.pointee.codecpar.pointee.codec_tag = 0
            dst.pointee.time_base = src.pointee.time_base
            dst.pointee.disposition = src.pointee.disposition
            dst.pointee.avg_frame_rate = src.pointee.avg_frame_rate
            dst.pointee.r_frame_rate = src.pointee.r_frame_rate
            dst.pointee.sample_aspect_ratio = src.pointee.sample_aspect_ratio
            try FFmpegError.check(av_dict_copy(&dst.pointee.metadata, src.pointee.metadata, 0), "copy dvd stream metadata")
            av_dict_set(&dst.pointee.metadata, "DURATION", nil, 0)
            streamMap[srcIndex] = Int(dst.pointee.index)
        }
        guard !streamMap.isEmpty, let primaryDstIndex = streamMap[primaryIndex] else {
            throw EngineError.noPlayableStream
        }

        if muxerName == "matroska" {
            try attachChapters(from: input, spec: spec, chapterRange: chapterRange, to: output)
        }

        try FFmpegError.check(avio_open(&output.pointee.pb, path, AVIO_FLAG_WRITE), "open dvd export file")
        defer { if output.pointee.pb != nil { avio_closep(&output.pointee.pb) } }

        try FFmpegError.check(avformat_write_header(output, nil), "write dvd export header")

        var ownedPacket = av_packet_alloc()
        defer { av_packet_free(&ownedPacket) }
        guard let packet = ownedPacket else {
            throw ClipExportError.exportFailed("Packet allocation failed")
        }

        let expectedDurationSeconds = expectedDuration(input: input, spec: spec, chapterRange: chapterRange)
        var baseShiftTicks: Int64?
        var lastOutputDTS: [Int: Int64] = [:]
        var lastProgress = 0.0
        var packetsWritten = 0

        while true {
            try Task.checkCancellation()
            let status = av_read_frame(input, packet)
            if status == reel_averror_eof() { break }
            if status == reel_averror_eagain() { continue }
            try FFmpegError.check(status, "read dvd export packet")
            defer { av_packet_unref(packet) }

            let srcIdx = Int(packet.pointee.stream_index)
            guard let dstIdx = streamMap[srcIdx],
                  let srcStream = reader.stream(srcIdx),
                  let dstStream = output.pointee.streams[dstIdx] else {
                continue
            }

            let srcTB = srcStream.pointee.time_base
            let dstTB = dstStream.pointee.time_base

            // Shift timestamps if the initial reordered MPEG-2 DTS is negative so Matroska clusters stay >= 0.
            if baseShiftTicks == nil {
                let firstDTS = packet.pointee.dts != reel_av_nopts() ? packet.pointee.dts : packet.pointee.pts
                if firstDTS != reel_av_nopts(), firstDTS < 0 {
                    baseShiftTicks = -firstDTS
                } else {
                    baseShiftTicks = 0
                }
            }
            let shift = baseShiftTicks ?? 0
            if shift != 0 {
                if packet.pointee.pts != reel_av_nopts() { packet.pointee.pts += shift }
                if packet.pointee.dts != reel_av_nopts() { packet.pointee.dts += shift }
            }

            if dstIdx == primaryDstIndex, let progress, expectedDurationSeconds > 0 {
                let rawStamp = packet.pointee.pts != reel_av_nopts() ? packet.pointee.pts : packet.pointee.dts
                if rawStamp != reel_av_nopts(), srcTB.den > 0 {
                    let seconds = Double(rawStamp) * Double(srcTB.num) / Double(srcTB.den)
                    let fraction = min(0.999, max(0, seconds / expectedDurationSeconds))
                    if fraction >= lastProgress + 0.01 {
                        progress(fraction)
                        lastProgress = fraction
                    }
                }
            }

            packet.pointee.stream_index = Int32(dstIdx)
            packet.pointee.pos = -1
            av_packet_rescale_ts(packet, srcTB, dstTB)

            // Guard per-stream DTS monotonicity across cell/VOB transitions and millisecond rounding.
            let nopts = reel_av_nopts()
            if packet.pointee.dts == nopts, packet.pointee.pts != nopts {
                packet.pointee.dts = packet.pointee.pts
            }
            if packet.pointee.dts != nopts {
                if let prev = lastOutputDTS[dstIdx], packet.pointee.dts <= prev {
                    packet.pointee.dts = prev + 1
                }
                if packet.pointee.pts != nopts, packet.pointee.pts < packet.pointee.dts {
                    packet.pointee.pts = packet.pointee.dts
                }
                lastOutputDTS[dstIdx] = packet.pointee.dts
            }

            try FFmpegError.check(av_interleaved_write_frame(output, packet), "write dvd export packet")
            packetsWritten += 1
        }

        guard packetsWritten > 0 else {
            throw PsychoFrameError.dvdReadFailed("DVD title \(spec.titleInfo.titleIndex) produced no packets during export.")
        }

        try FFmpegError.check(av_write_trailer(output), "write dvd export trailer")
        try FFmpegError.check(avio_closep(&output.pointee.pb), "close dvd export file")
    }

    private static func attachChapters(
        from input: UnsafeMutablePointer<AVFormatContext>,
        spec: DVDTitleOpenSpec,
        chapterRange: ClosedRange<Int>?,
        to output: UnsafeMutablePointer<AVFormatContext>
    ) throws {
        struct ChapterRecord {
            let id: Int64
            let timeBase: AVRational
            let start: Int64
            let end: Int64
            let title: String
        }

        var records: [ChapterRecord] = []
        let inputCount = Int(input.pointee.nb_chapters)
        if inputCount > 0, let inputChapters = input.pointee.chapters {
            records.reserveCapacity(inputCount)
            for idx in 0..<inputCount {
                guard let ch = inputChapters[idx]?.pointee else { continue }
                let existingTitle = av_dict_get(ch.metadata, "title", nil, 0).map { String(cString: $0.pointee.value) }
                let chapterNumber = (chapterRange?.lowerBound ?? 1) + idx
                records.append(ChapterRecord(
                    id: Int64(idx + 1),
                    timeBase: ch.time_base,
                    start: max(0, ch.start),
                    end: max(ch.start, ch.end),
                    title: existingTitle ?? "Chapter \(chapterNumber)"
                ))
            }
        } else {
            let catalogChapters = spec.titleInfo.chapters
            let selected: [DVDChapterInfo]
            if let chapterRange {
                selected = catalogChapters.filter { chapterRange.contains($0.index) }
            } else {
                selected = catalogChapters
            }
            let originTicks = selected.first?.startTime.rawPTS ?? 0
            for (idx, chapter) in selected.enumerated() {
                let startTicks = max(0, chapter.startTime.rawPTS - originTicks)
                let endTicks = startTicks + max(0, chapter.duration.rawPTS)
                records.append(ChapterRecord(
                    id: Int64(idx + 1),
                    timeBase: AVRational(num: 1, den: 90_000),
                    start: startTicks,
                    end: endTicks,
                    title: "Chapter \(chapter.index)"
                ))
            }
        }

        guard !records.isEmpty else { return }
        guard let rawArray = av_calloc(records.count, MemoryLayout<UnsafeMutablePointer<AVChapter>?>.size) else {
            throw FFmpegError(code: reel_averror(ENOMEM), operation: "allocate dvd export chapters")
        }
        let chapterArray = rawArray.assumingMemoryBound(to: UnsafeMutablePointer<AVChapter>?.self)
        output.pointee.chapters = chapterArray
        output.pointee.nb_chapters = 0

        for (idx, rec) in records.enumerated() {
            guard let rawChapter = av_mallocz(MemoryLayout<AVChapter>.size) else {
                throw FFmpegError(code: reel_averror(ENOMEM), operation: "allocate dvd export chapter")
            }
            let chapter = rawChapter.assumingMemoryBound(to: AVChapter.self)
            chapter.pointee.id = rec.id
            chapter.pointee.time_base = rec.timeBase
            chapter.pointee.start = rec.start
            chapter.pointee.end = rec.end
            av_dict_set(&chapter.pointee.metadata, "title", rec.title, 0)
            chapterArray[idx] = chapter
            output.pointee.nb_chapters = UInt32(idx + 1)
        }
    }

    private static func expectedDuration(
        input: UnsafeMutablePointer<AVFormatContext>,
        spec: DVDTitleOpenSpec,
        chapterRange: ClosedRange<Int>?
    ) -> Double {
        if input.pointee.duration > 0 {
            return Double(input.pointee.duration) / Double(reel_av_time_base())
        }
        if let chapterRange {
            let ticks = spec.titleInfo.chapters
                .filter { chapterRange.contains($0.index) }
                .reduce(Int64(0)) { $0 + $1.duration.rawPTS }
            return Double(ticks) / 90_000.0
        }
        return spec.titleInfo.duration.cmTime.seconds
    }
}

extension PsychoFrameTools {
    /// Losslessly stream-copies a single DVD title (or chapter range) from a `VIDEO_TS` folder
    /// into `.mkv` (primary, preserving MPEG-2 bitstream + RFF flags, all audio streams, VobSub
    /// subtitle tracks with 16-color CLUT extradata, and DVD chapters) or `.ts`/`.mpg`.
    @concurrent
    public static func exportDVDTitleLossless(
        from folderURL: URL,
        titleIndex: Int,
        angle: Int = 1,
        chapterRange: ClosedRange<Int>? = nil,
        to destinationURL: URL,
        dvdCSSLibraryPath: URL? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try await DVDProviderRegistry.provider().exportTitleLossless(
            from: folderURL,
            titleIndex: titleIndex,
            angle: angle,
            chapterRange: chapterRange,
            to: destinationURL,
            dvdCSSLibraryPath: dvdCSSLibraryPath,
            progress: progress
        )
    }
}
