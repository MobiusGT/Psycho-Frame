import CReelDeps
import CryptoKit
import Foundation
import ReelCore
import ReelEngine

extension PsychoFrameTools {
    /// Stream-copies a Blu-ray playlist, or a 1-based chapter range of it, into a Matroska file:
    /// the main video, every audio and PGS track with STN languages, and the playlist chapters,
    /// on one monotonic timeline across PlayItems. LPCM is rewrapped as big-endian PCM without
    /// decoding. Progress runs from 0 to 1; cancelling the task stops reading and removes the
    /// partial file. Works in both build flavors (requires a decrypted BDMV folder).
    @concurrent
    public static func exportBDMVPlaylistLossless(
        from folderURL: URL,
        playlistID: Int,
        angle: Int = 1,
        chapterRange: ClosedRange<Int>? = nil,
        to destinationURL: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        _ = try await exportBDMVPlaylistLosslessWithReport(
            from: folderURL, playlistID: playlistID, angle: angle, chapterRange: chapterRange,
            to: destinationURL, progress: progress
        )
    }

    /// Computes an exact pre-flight remux plan for a Blu-ray playlist or 1-based chapter range
    /// without opening an output file or creating directories.
    ///
    /// To calculate exact repacked payload totals (including Blu-ray LPCM rewrapping and merged PGS
    /// display sets), keyframe lead-in, and approximate Matroska container overhead, this method
    /// demuxes and reads the selected packet range across the playlist's `.m2ts` clips. On large
    /// playlists mounted over SMB or other network shares, pre-flight inspection incurs the same
    /// sequential read I/O cost as the selected range; run it in a cancellable task and cancel the
    /// task to abort blocking reads immediately.
    @concurrent
    public static func inspectBDMVPlaylistRemux(
        from folderURL: URL, playlistID: Int, angle: Int = 1, chapterRange: ClosedRange<Int>? = nil
    ) async throws -> BDMVRemuxPlan {
        try await BDMVPlaylistExporter.process(
            from: folderURL, playlistID: playlistID, angle: angle, chapterRange: chapterRange,
            destination: nil, progress: nil
        ).plan
    }

    /// Copies a playlist or contiguous one-based chapter range and reports the retained GOPs,
    /// stream payloads and timing corrections. Publishes the file only after a successful close.
    @concurrent
    public static func exportBDMVPlaylistLosslessWithReport(
        from folderURL: URL, playlistID: Int, angle: Int = 1, chapterRange: ClosedRange<Int>? = nil,
        to destinationURL: URL, progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> BDMVRemuxReport {
        try await BDMVPlaylistExporter.export(
            from: folderURL, playlistID: playlistID, angle: angle, chapterRange: chapterRange,
            to: destinationURL, progress: progress
        )
    }
}

enum BDMVPlaylistExporter {
    private static let ticks = AVRational(num: 1, den: 90_000)

    static func export(
        from folderURL: URL, playlistID: Int, angle: Int, chapterRange: ClosedRange<Int>?,
        to destinationURL: URL, progress: (@Sendable (Double) -> Void)?
    ) async throws -> BDMVRemuxReport {
        try Task.checkCancellation()
        guard destinationURL.isFileURL, !destinationURL.hasDirectoryPath else {
            throw ClipExportError.invalidDestination("Expected a local destination file URL")
        }
        let ext = destinationURL.pathExtension.lowercased()
        guard ext == "mkv" else { throw ClipExportError.unsupportedFormat(ext) }
        let files = FileManager.default
        let destinationPath = destinationURL.path(percentEncoded: false)
        guard !files.fileExists(atPath: destinationPath) else { throw ClipExportError.destinationExists(destinationPath) }

        let folder = destinationURL.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let stage = folder.appending(path: ".bdmv-export-\(UUID().uuidString).mkv")
        defer { try? files.removeItem(at: stage) }

        let result = try await process(
            from: folderURL, playlistID: playlistID, angle: angle, chapterRange: chapterRange,
            destination: stage, progress: progress
        )
        let size = try files.attributesOfItem(atPath: stage.path(percentEncoded: false))[.size] as? NSNumber
        guard let size else { throw ClipExportError.exportFailed("Cannot measure Matroska output") }
        try Task.checkCancellation()
        try files.moveItem(at: stage, to: destinationURL)
        progress?(1)
        return BDMVRemuxReport(
            plan: result.plan, actualTimeRange: result.plan.plannedTimeRange,
            timestampCorrections: result.corrections, streamStats: result.stats, actualOutputBytes: size.uint64Value,
            provenance: result.provenance
        )
    }

    struct Measurements: Sendable {
        let plan: BDMVRemuxPlan
        let corrections: BDMVTimestampCorrections
        let stats: [BDMVRemuxStreamStats]
        let provenance: ProcessingProvenance
    }

    static func process(
        from folderURL: URL, playlistID: Int, angle: Int, chapterRange: ClosedRange<Int>?,
        destination: URL?, progress: (@Sendable (Double) -> Void)?
    ) async throws -> Measurements {
        try Task.checkCancellation()
        let provider = BDMVProviderRegistry.provider
        let playlist = try provider.playlist(at: folderURL, playlistID: playlistID)
        let chapters: [BDMVChapterInfo]
        if let chapterRange {
            guard chapterRange.lowerBound >= 1, chapterRange.upperBound <= playlist.chapters.count else {
                throw PsychoFrameError.bdmvChapterRangeInvalid(requested: chapterRange, available: playlist.chapters.count)
            }
            chapters = Array(playlist.chapters[(chapterRange.lowerBound - 1)...(chapterRange.upperBound - 1)])
        } else {
            chapters = playlist.chapters
        }
        let target = try provider.openTarget(playlist: playlist, angle: angle)
        let start = chapterRange == nil ? 0 : chapters.first?.startTime.rawPTS ?? 0
        let end = chapters.last.map { $0.startTime.rawPTS + $0.duration.rawPTS } ?? playlist.duration.rawPTS

        if destination != nil { progress?(0) }
        let interrupt = ReadInterrupt()
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let reader = try ReelEngine.MediaSource(
                    url: target.url, interrupt: interrupt, trackLog: false, inputFormat: target.inputFormat
                )
                var remuxer = try Remuxer(reader: reader, stage: destination)
                try remuxer.run(chapters: chapters, start: start, end: end, finalEnd: end >= playlist.duration.rawPTS, progress: progress)
                try Task.checkCancellation()
                return remuxer.measurements(playlist: playlist, angle: angle, range: chapterRange, start: start, end: end)
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            interrupt.abort()
        }
    }

    private static func time(_ stamp: Int64) -> RationalTime {
        RationalTime(rawPTS: stamp, timebase: Rational(1, 90_000))
    }

    /// How one source stream reaches the file.
    private enum Lane {
        case copy
        /// Blu-ray LPCM: drop the 4-byte header and the pad channel, restore FFmpeg channel order.
        case lpcm(bytesPerSample: Int)
        /// PGS: one block per display set (PCS through END), as the Matroska PGS mapping expects.
        case pgs
    }

    private struct Output {
        let index: Int
        let lane: Lane
    }

    /// A PCS owns the timestamp. Continuations can lack timestamps and a packet can contain several sets.
    struct PGSAssembler {
        struct DisplaySet {
            var bytes: [UInt8] = []
            let pts: Int64
            let dts: Int64
        }

        private var pending: DisplaySet?
        private var item: Int64?

        mutating func append(_ bytes: [UInt8], pts: Int64?, dts: Int64, position: Int64) throws -> [DisplaySet] {
            if position >= 0 {
                let next = position >> 40
                if let item, item != next { pending = nil }
                item = next
            }
            var complete: [DisplaySet] = []
            var offset = 0
            while offset < bytes.count {
                guard bytes.count - offset >= 3 else { throw ClipExportError.exportFailed("Truncated PGS header") }
                let type = bytes[offset]
                let length = Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2])
                let end = offset + 3 + length
                guard end <= bytes.count, type != 0x80 || length == 0 else {
                    throw ClipExportError.exportFailed("Invalid PGS segment length")
                }
                if type == 0x16 { pending = pts.map { DisplaySet(pts: $0, dts: dts) } }
                guard (pending?.bytes.count ?? 0) <= Int(Int32.max) - (end - offset) else {
                    throw ClipExportError.exportFailed("PGS display set too large")
                }
                pending?.bytes.append(contentsOf: bytes[offset..<end])
                if type == 0x80, let set = pending {
                    complete.append(set)
                    pending = nil
                }
                offset = end
            }
            return complete
        }
    }

    struct Remuxer: ~Copyable {
        let reader: ReelEngine.MediaSource
        let path: String?
        private var stats: [BDMVRemuxStreamStats] = []
        private var omissions: [BDMVOmittedStream] = []
        private var chapterTable: [BDMVRemuxChapter] = []
        private var lastEnd: Int64?
        private var synthesized = 0
        private var advanced = 0
        private var raised = 0
        let output: UnsafeMutablePointer<AVFormatContext>
        private var outputs: [Int: Output] = [:]
        private var lastDTS: [Int: Int64] = [:]
        private var displaySets: [Int: PGSAssembler] = [:]
        private var anchor: Int64 = 0
        private let packet: UnsafeMutablePointer<AVPacket>?

        init(reader: ReelEngine.MediaSource, stage: URL?) throws {
            self.reader = reader
            path = stage?.path(percentEncoded: false)
            var allocated: UnsafeMutablePointer<AVFormatContext>?
            try FFmpegError.check(avformat_alloc_output_context2(&allocated, nil, "matroska", nil), "allocate Blu-ray export muxer")
            guard let allocated else { throw ClipExportError.unsupportedFormat("mkv") }
            output = allocated
            packet = av_packet_alloc()
        }

        deinit {
            var owned = packet
            av_packet_free(&owned)
            // A finished export closed its file already; this releases a failed or cancelled one.
            if output.pointee.pb != nil { avio_closep(&output.pointee.pb) }
            avformat_free_context(output)
        }

        mutating func run(
            chapters: [BDMVChapterInfo], start: Int64, end: Int64, finalEnd: Bool,
            progress: (@Sendable (Double) -> Void)?
        ) throws {
            guard let packet, let primary = reader.videoStreamIndex ?? reader.audioStreamIndex else {
                throw EngineError.noPlayableStream
            }
            try addStreams()
            guard outputs[primary] != nil else { throw EngineError.noPlayableStream }
            // The PGS frame merge filter is not in the build; display sets are merged here.
            output.pointee.flags &= ~AVFMT_FLAG_AUTO_BSF

            let pending = try lead(start: start)
            try attachChapters(chapters, start: start)
            if let path {
                try FFmpegError.check(avio_open(&output.pointee.pb, path, AVIO_FLAG_WRITE), "open Blu-ray export file")
                try FFmpegError.check(avformat_write_header(output, nil), "write Blu-ray export header")
            }

            let span = Double(max(1, end - anchor))
            var lastProgress = 0.0
            for item in pending {
                try Task.checkCancellation()
                try FFmpegError.check(item.reference(into: packet), "reference Blu-ray packet")
                defer { av_packet_unref(packet) }
                try handle(packet, primary: primary, end: end, finalEnd: finalEnd)
            }
            while true {
                try Task.checkCancellation()
                let status = try reader.readFrame(into: packet)
                if status == reel_averror_eof() { break }
                if status == reel_averror_eagain() { continue }
                try FFmpegError.check(status, "read Blu-ray packet")
                defer { av_packet_unref(packet) }
                let stamp = Self.stamp(packet, reader: reader)
                if Int(packet.pointee.stream_index) == primary, let stamp {
                    let isKey = packet.pointee.flags & AV_PKT_FLAG_KEY != 0
                    if !finalEnd, stamp >= end, isKey || reader.videoStreamIndex == nil { break }
                    if let progress {
                        let fraction = min(0.999, max(0, Double(stamp - anchor) / span))
                        if fraction >= lastProgress + 0.01 {
                            progress(fraction)
                            lastProgress = fraction
                        }
                    }
                }
                try handle(packet, primary: primary, end: end, finalEnd: finalEnd)
            }
            guard path != nil else { return }
            try FFmpegError.check(av_write_trailer(output), "finish Blu-ray export")
            try FFmpegError.check(avio_closep(&output.pointee.pb), "close Blu-ray export")
        }

        private mutating func addStreams() throws {
            for index in 0..<reader.streamCount {
                guard let source = reader.stream(index),
                      let parameters = source.pointee.codecpar else { continue }
                let type = parameters.pointee.codec_type
                let codec = parameters.pointee.codec_id
                let pid = Int(source.pointee.id)
                let name = String(cString: avcodec_get_name(codec))
                func descriptor(_ output: String?) -> BDMVRemuxStream {
                    .init(pid: pid, sourceIndex: index, codec: name, outputCodec: output)
                }
                guard reader.mapsPlayItemStream(source) else {
                    omissions.append(.init(stream: descriptor(nil), reason: .unmappedStream))
                    continue
                }
                guard codec != AV_CODEC_ID_NONE else {
                    omissions.append(.init(stream: descriptor(nil), reason: .unsupportedCodec))
                    continue
                }
                let lane: Lane
                switch type {
                case AVMEDIA_TYPE_VIDEO where index == reader.videoStreamIndex:
                    lane = .copy
                case AVMEDIA_TYPE_AUDIO:
                    lane = codec == AV_CODEC_ID_PCM_BLURAY
                        ? .lpcm(bytesPerSample: parameters.pointee.format == AV_SAMPLE_FMT_S16.rawValue ? 2 : 3)
                        : .copy
                case AVMEDIA_TYPE_SUBTITLE where codec == AV_CODEC_ID_HDMV_PGS_SUBTITLE:
                    lane = .pgs
                default:
                    let reason: BDMVOmittedStreamReason = switch type {
                    case AVMEDIA_TYPE_VIDEO: .secondaryVideo
                    case AVMEDIA_TYPE_SUBTITLE: .unsupportedCodec
                    default: .unsupportedMediaType
                    }
                    omissions.append(.init(stream: descriptor(nil), reason: reason))
                    continue
                }
                if case .copy = lane, avformat_query_codec(output.pointee.oformat, codec, FF_COMPLIANCE_NORMAL) == 0 {
                    omissions.append(.init(stream: descriptor(nil), reason: .unsupportedCodec))
                    continue
                }
                guard let destination = avformat_new_stream(output, nil) else {
                    throw ClipExportError.exportFailed("Cannot allocate export stream \(index)")
                }
                try FFmpegError.check(avcodec_parameters_copy(destination.pointee.codecpar, parameters), "copy Blu-ray codec parameters")
                let target = destination.pointee.codecpar.pointee
                destination.pointee.codecpar.pointee.codec_tag = 0
                if case .lpcm(let width) = lane {
                    destination.pointee.codecpar.pointee.codec_id = width == 2 ? AV_CODEC_ID_PCM_S16BE : AV_CODEC_ID_PCM_S24BE
                    destination.pointee.codecpar.pointee.bits_per_coded_sample = Int32(width * 8)
                    destination.pointee.codecpar.pointee.bits_per_raw_sample = Int32(width * 8)
                    destination.pointee.codecpar.pointee.block_align = Int32(width) * target.ch_layout.nb_channels
                }
                destination.pointee.time_base = source.pointee.time_base
                destination.pointee.disposition = source.pointee.disposition
                destination.pointee.avg_frame_rate = source.pointee.avg_frame_rate
                destination.pointee.r_frame_rate = source.pointee.r_frame_rate
                destination.pointee.sample_aspect_ratio = source.pointee.sample_aspect_ratio
                try FFmpegError.check(av_dict_copy(&destination.pointee.metadata, source.pointee.metadata, 0), "copy Blu-ray stream metadata")
                av_dict_set(&destination.pointee.metadata, "DURATION", nil, 0)
                let outputName = String(cString: avcodec_get_name(destination.pointee.codecpar.pointee.codec_id))
                stats.append(.init(stream: descriptor(outputName)))
                outputs[index] = Output(index: Int(destination.pointee.index), lane: lane)
            }
        }

        /// Reads to the last video keyframe at or before `start` (or the first one after it) and
        /// makes it time zero. Returns the packets read; those before the keyframe are dropped later.
        private mutating func lead(start: Int64) throws -> [Packet] {
            anchor = start
            guard let video = reader.videoStreamIndex else { return [] }
            // Keep the owning Packet wrappers so a read failure or cancellation releases every reference.
            var pending: [Packet] = []
            var anchored = false
            func take(_ source: Packet) -> Bool {
                pending.append(source)
                guard source.streamIndex == video,
                      let stamp = source.time?.value(timeBaseNum: 1, timeBaseDen: 90_000) else { return false }
                if source.isKeyframe, stamp <= start || !anchored {
                    anchor = stamp
                    anchored = true
                    return stamp >= start
                }
                let decoded = source.dts?.value(timeBaseNum: 1, timeBaseDen: 90_000) ?? stamp
                return anchored && decoded > start
            }
            if start > 0 {
                let buffered = try reader.seekVerified(toKeyframe: MediaTime(value: start, timeBaseNum: 1, timeBaseDen: 90_000))
                for item in buffered {
                    if take(item) { return pending }
                }
            }
            while true {
                try Task.checkCancellation()
                guard let item = try reader.readPacket() else {
                    guard anchored else { throw ClipExportError.exportFailed("No Blu-ray video keyframe") }
                    return pending
                }
                if take(item) { return pending }
            }
        }

        /// Writes `packet` when it belongs to the export window. Returns false when it was skipped.
        @discardableResult
        private mutating func handle(_ packet: UnsafeMutablePointer<AVPacket>, primary: Int, end: Int64, finalEnd: Bool) throws -> Bool {
            let index = Int(packet.pointee.stream_index)
            guard let route = outputs[index] else { return false }
            let stamp = Self.stamp(packet, reader: reader)
            let inRange = stamp.map { $0 >= anchor && (finalEnd || index == primary || $0 < end) } ?? false
            switch route.lane {
            case .copy:
                guard inRange else { return false }
                try write(packet, source: index)
            case .lpcm(let width):
                guard inRange else { return false }
                guard let channels = reader.stream(index)?.pointee.codecpar.pointee.ch_layout.nb_channels,
                      let bytes = Self.repackLPCM(packet, bytesPerSample: width, channels: Int(channels)) else {
                    throw ClipExportError.exportFailed("Invalid Blu-ray LPCM packet")
                }
                try write(bytes: bytes, from: packet, source: index, pts: packet.pointee.pts, dts: packet.pointee.dts)
            case .pgs:
                let bytes = Array(UnsafeBufferPointer(start: packet.pointee.data, count: Int(packet.pointee.size)))
                let pts = packet.pointee.pts == reel_av_nopts() ? packet.pointee.dts : packet.pointee.pts
                let dts = packet.pointee.dts == reel_av_nopts() ? pts : packet.pointee.dts
                let sets = try displaySets[index, default: PGSAssembler()].append(
                    bytes, pts: inRange ? pts : nil, dts: dts, position: packet.pointee.pos
                )
                for set in sets {
                    try write(bytes: set.bytes, from: nil, source: index, pts: set.pts, dts: set.dts)
                }
            }
            return true
        }

        private mutating func write(bytes: [UInt8], from source: UnsafeMutablePointer<AVPacket>?, source index: Int, pts: Int64, dts: Int64) throws {
            var made = av_packet_alloc()
            defer { av_packet_free(&made) }
            guard let made, av_new_packet(made, Int32(bytes.count)) >= 0 else {
                throw ClipExportError.exportFailed("Packet allocation failed")
            }
            if let source { try FFmpegError.check(av_packet_copy_props(made, source), "copy Blu-ray packet properties") }
            bytes.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress { made.pointee.data.update(from: base, count: bytes.count) }
            }
            made.pointee.pts = pts
            made.pointee.dts = dts
            made.pointee.stream_index = Int32(index)
            if source == nil { made.pointee.flags |= AV_PKT_FLAG_KEY }
            try write(made, source: index)
        }

        /// Moves to export time (zero at the anchor keyframe), keeps DTS rising, and muxes.
        private mutating func write(_ packet: UnsafeMutablePointer<AVPacket>, source index: Int) throws {
            guard let route = outputs[index], let stream = reader.stream(index),
                  let destination = output.pointee.streams[route.index] else { return }
            let sourceBase = stream.pointee.time_base
            stats[route.index].packetCount += 1
            stats[route.index].byteCount += UInt64(packet.pointee.size)
            if index == (reader.videoStreamIndex ?? reader.audioStreamIndex), let stamp = Self.stamp(packet, reader: reader) {
                let duration = av_rescale_q(packet.pointee.duration, sourceBase, BDMVPlaylistExporter.ticks)
                lastEnd = max(lastEnd ?? stamp, stamp + max(0, duration))
            }
            guard path != nil else { return }
            let shift = av_rescale_q(anchor, BDMVPlaylistExporter.ticks, sourceBase)
            let nopts = reel_av_nopts()
            if packet.pointee.pts != nopts { packet.pointee.pts -= shift }
            if packet.pointee.dts != nopts { packet.pointee.dts -= shift }
            packet.pointee.stream_index = Int32(route.index)
            packet.pointee.pos = -1
            av_packet_rescale_ts(packet, sourceBase, destination.pointee.time_base)
            if packet.pointee.dts == nopts, packet.pointee.pts != nopts {
                packet.pointee.dts = packet.pointee.pts
                synthesized += 1
            }
            if packet.pointee.dts != nopts {
                if let previous = lastDTS[route.index], packet.pointee.dts <= previous {
                    packet.pointee.dts = previous + 1
                    advanced += 1
                }
                if packet.pointee.pts != nopts, packet.pointee.pts < packet.pointee.dts {
                    packet.pointee.pts = packet.pointee.dts
                    raised += 1
                }
                lastDTS[route.index] = packet.pointee.dts
            }
            try FFmpegError.check(av_interleaved_write_frame(output, packet), "write Blu-ray stream copy")
        }

        private mutating func attachChapters(_ chapters: [BDMVChapterInfo], start: Int64) throws {
            guard !chapters.isEmpty else { return }
            guard let storage = av_calloc(chapters.count, MemoryLayout<UnsafeMutablePointer<AVChapter>?>.size) else {
                throw ClipExportError.exportFailed("Cannot allocate chapter table")
            }
            let list = storage.assumingMemoryBound(to: UnsafeMutablePointer<AVChapter>?.self)
            output.pointee.chapters = list
            output.pointee.nb_chapters = 0
            for (index, chapter) in chapters.enumerated() {
                guard let memory = av_mallocz(MemoryLayout<AVChapter>.size) else {
                    throw FFmpegError(code: reel_averror(ENOMEM), operation: "allocate Blu-ray export chapter")
                }
                let item = memory.assumingMemoryBound(to: AVChapter.self)
                let begin = index == 0 && start > 0 ? 0 : max(0, chapter.startTime.rawPTS - anchor)
                item.pointee.id = Int64(index + 1)
                item.pointee.time_base = BDMVPlaylistExporter.ticks
                item.pointee.start = begin
                item.pointee.end = max(begin, chapter.startTime.rawPTS + chapter.duration.rawPTS - anchor)
                chapterTable.append(.init(
                    sourceIndex: chapter.index, startTime: BDMVPlaylistExporter.time(begin),
                    endTime: BDMVPlaylistExporter.time(item.pointee.end)
                ))
                av_dict_set(&item.pointee.metadata, "title", "Chapter \(chapter.index)", 0)
                list[index] = item
                output.pointee.nb_chapters = UInt32(index + 1)
            }
        }

        /// The packet's presentation (or decode) time in 90 kHz playlist ticks.
        static func stamp(_ packet: UnsafePointer<AVPacket>, reader: ReelEngine.MediaSource) -> Int64? {
            let value = packet.pointee.pts != reel_av_nopts() ? packet.pointee.pts : packet.pointee.dts
            guard value != reel_av_nopts(), let stream = reader.stream(Int(packet.pointee.stream_index)) else { return nil }
            return av_rescale_q(value, stream.pointee.time_base, BDMVPlaylistExporter.ticks)
        }

        /// Blu-ray LPCM to interleaved big-endian PCM in FFmpeg channel order, from the packet header.
        static func repackLPCM(_ packet: UnsafePointer<AVPacket>, bytesPerSample width: Int, channels: Int) -> [UInt8]? {
            let size = Int(packet.pointee.size)
            guard size > 4, let data = packet.pointee.data, width == 2 || width == 3 else { return nil }
            let depth = data[3] >> 6
            guard depth != 0, (depth == 1 ? 2 : 3) == width else { return nil }
            let assignment = Int(data[2] >> 4)
            let counts = [0, 1, 0, 2, 3, 3, 4, 4, 5, 6, 7, 8]
            guard assignment < counts.count, counts[assignment] == channels, channels > 0 else { return nil }
            let order: [Int] = switch channels {
            case 6 where assignment == 9: [0, 1, 2, 4, 5, 3]
            case 7: [0, 1, 2, 5, 3, 4, 6]
            case 8: [0, 1, 2, 6, 4, 5, 7, 3]
            default: Array(0..<channels)
            }
            let stored = (channels + 1) & ~1
            let frame = stored * width
            guard (size - 4).isMultiple(of: frame) else { return nil }
            let frames = (size - 4) / frame
            var result = [UInt8](repeating: 0, count: frames * channels * width)
            for index in 0..<frames {
                let source = 4 + index * frame
                let destination = index * channels * width
                for channel in 0..<channels {
                    let from = source + channel * width
                    let to = destination + order[channel] * width
                    for byte in 0..<width { result[to + byte] = data[from + byte] }
                }
            }
            return result
        }
    }
}

extension BDMVPlaylistExporter.Remuxer {
    fileprivate func measurements(
        playlist: BDMVPlaylistInfo, angle: Int, range: ClosedRange<Int>?, start: Int64, end: Int64
    ) -> BDMVPlaylistExporter.Measurements {
        let included = stats.map(\.stream)
        var omitted = omissions
        let exposed = Set((included + omissions.map(\.stream)).map(\.pid))
        for track in playlist.videoTracks + playlist.audioTracks + playlist.subtitleTracks where !exposed.contains(track.pid) {
            let stream = BDMVRemuxStream(pid: track.pid, sourceIndex: nil, codec: track.codec, outputCodec: nil)
            omitted.append(.init(stream: stream, reason: .missingFromTransport))
        }
        let primary = reader.videoStreamIndex ?? reader.audioStreamIndex ?? 0
        let hasEL = reader.videoStreamIndex.flatMap { reader.stream($0) }.flatMap { DolbyVisionProbe.config(of: $0) }?.el == true
        let all = included + omitted.map(\.stream)
        let separate = omitted.contains { entry in
            entry.stream.pid == 0x1015 || entry.stream.sourceIndex.flatMap { reader.stream($0) }
                .flatMap { DolbyVisionProbe.config(of: $0) }?.el == true
        }
        let time = BDMVPlaylistExporter.time
        let finish = lastEnd ?? end
        let plan = BDMVRemuxPlan(
            playlistID: playlist.playlistID, angle: angle, chapterRange: range,
            requestedTimeRange: .init(start: time(start), end: time(end)),
            plannedTimeRange: .init(start: time(anchor), end: time(finish)),
            estimatedKeyframeLeadIn: time(max(0, start - anchor)), includedStreams: included, omittedStreams: omitted,
            sharedPIDAudioStatus: BDMVPlaylistExporter.audioStatus(all),
            dolbyVisionELStatus: separate ? .separateLayerOmitted : (hasEL ? .preservedInPrimary : .notDetected),
            chapters: chapterTable, estimatedOutputBytes: stats.reduce(4_096) { $0 + $1.byteCount + $1.packetCount * 8 }
        )
        var offsets: [Int: Int64] = [:]
        for item in playlist.playItems where item.startTime.rawPTS < finish && item.startTime.rawPTS + item.duration.rawPTS > anchor {
            offsets[item.index] = item.startTime.rawPTS - Int64(item.inTime) * 2
        }
        let corrections = BDMVTimestampCorrections(
            origin: time(anchor), playItemOffsets: offsets, synthesizedDTS: synthesized, advancedDTS: advanced, raisedPTS: raised
        )
        let provenance = ProcessingProvenance.offClock(
            source: "\(playlist.fileURL.absoluteString)#angle=\(angle)", index: primary, time: time(anchor),
            input: "compressed packets", output: "Matroska", renderer: "BDMV stream copy", depth: 0
        )
        return .init(plan: plan, corrections: corrections, stats: stats, provenance: provenance)
    }
}

extension BDMVPlaylistExporter {
    static func audioStatus(_ streams: [BDMVRemuxStream]) -> BDMVSharedPIDAudioStatus {
        let lossless = streams.filter { $0.codec == "truehd" }
        guard !lossless.isEmpty else { return .notDetected }
        var paired = 0
        for track in lossless {
            guard let core = streams.first(where: { $0.pid == track.pid && $0.codec == "ac3" }) else { continue }
            guard track.outputCodec != nil, core.outputCodec != nil else { return .partiallyOmitted }
            paired += 1
        }
        if paired == 0 { return .coreNotExposed }
        return paired == lossless.count ? .bothIncluded : .partiallyOmitted
    }
}

extension ProcessingProvenance {
    static func offClock(
        source: String, index: Int, time: RationalTime?, input: String, output: String, renderer: String, depth: Int,
        fallbacks: [String] = []
    ) -> Self {
        let digest = SHA256.hash(data: Data(source.utf8))
        let identifier = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        let identity = FrameIdentity(
            sourceID: identifier, streamIndex: index, originalPTS: time,
            normalizedTimelinePTS: time ?? RationalTime(rawPTS: 0, timebase: Rational(1, 90_000)),
            decodePath: .offClockSoftware, timestampProvenance: time == nil ? .zeroFallback : .pts,
            timingConfidence: time == nil ? .uncertain : .exact
        )
        return Self(
            source: .init(streamID: String(index), fingerprint: Data(digest).base64EncodedString(), identity: identity),
            decode: .init(path: .offClockSoftware, pixelFormat: input, bitDepth: depth, av1FilmGrainApplied: false),
            color: .init(), precision: .init(intermediateFormat: input, outputFormat: output),
            environment: .init(renderer: renderer), result: .init(fallbacks: fallbacks)
        )
    }
}
