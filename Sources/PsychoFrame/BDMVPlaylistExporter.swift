import CReelDeps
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
    ) async throws {
        try Task.checkCancellation()
        guard destinationURL.isFileURL, !destinationURL.hasDirectoryPath else {
            throw ClipExportError.invalidDestination("Expected a local destination file URL")
        }
        let ext = destinationURL.pathExtension.lowercased()
        guard ext == "mkv" else { throw ClipExportError.unsupportedFormat(ext) }
        let files = FileManager.default
        let destinationPath = destinationURL.path(percentEncoded: false)
        guard !files.fileExists(atPath: destinationPath) else { throw ClipExportError.destinationExists(destinationPath) }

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
        let start = chapters.first?.startTime.rawPTS ?? 0
        let end = chapters.last.map { $0.startTime.rawPTS + $0.duration.rawPTS } ?? playlist.duration.rawPTS

        let folder = destinationURL.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let stage = folder.appending(path: ".bdmv-export-\(UUID().uuidString).mkv")
        defer { try? files.removeItem(at: stage) }

        progress?(0)
        let interrupt = ReadInterrupt()
        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let reader = try ReelEngine.MediaSource(
                    url: target.url, interrupt: interrupt, trackLog: false, inputFormat: target.inputFormat
                )
                var remuxer = try Remuxer(reader: reader, stage: stage)
                try remuxer.run(chapters: chapters, start: start, end: end, finalEnd: end >= playlist.duration.rawPTS, progress: progress)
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

    private struct Remuxer: ~Copyable {
        let reader: ReelEngine.MediaSource
        let path: String
        let output: UnsafeMutablePointer<AVFormatContext>
        private var outputs: [Int: Output] = [:]
        private var lastDTS: [Int: Int64] = [:]
        private var displaySets: [Int: (bytes: [UInt8], pts: Int64, dts: Int64)] = [:]
        private var anchor: Int64 = 0
        private let packet: UnsafeMutablePointer<AVPacket>?

        init(reader: ReelEngine.MediaSource, stage: URL) throws {
            self.reader = reader
            path = stage.path(percentEncoded: false)
            var allocated: UnsafeMutablePointer<AVFormatContext>?
            try FFmpegError.check(avformat_alloc_output_context2(&allocated, nil, "matroska", path), "allocate Blu-ray export muxer")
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
            defer { for item in pending { var owned: UnsafeMutablePointer<AVPacket>? = item; av_packet_free(&owned) } }
            try attachChapters(chapters)
            try FFmpegError.check(avio_open(&output.pointee.pb, path, AVIO_FLAG_WRITE), "open Blu-ray export file")
            try FFmpegError.check(avformat_write_header(output, nil), "write Blu-ray export header")

            let span = Double(max(1, end - anchor))
            var lastProgress = 0.0
            for item in pending {
                try handle(item, primary: primary, end: end, finalEnd: finalEnd)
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
            for (index, set) in displaySets where !set.bytes.isEmpty {
                try write(bytes: set.bytes, from: nil, source: index, pts: set.pts, dts: set.dts)
            }
            displaySets.removeAll()
            try FFmpegError.check(av_write_trailer(output), "finish Blu-ray export")
            avio_closep(&output.pointee.pb)
        }

        private mutating func addStreams() throws {
            for index in 0..<reader.streamCount {
                guard let source = reader.stream(index), let parameters = source.pointee.codecpar else { continue }
                let type = parameters.pointee.codec_type
                let codec = parameters.pointee.codec_id
                guard codec != AV_CODEC_ID_NONE else { continue }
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
                outputs[index] = Output(index: Int(destination.pointee.index), lane: lane)
            }
        }

        /// Reads to the last video keyframe at or before `start` (or the first one after it) and
        /// makes it time zero. Returns the packets read; those before the keyframe are dropped later.
        private mutating func lead(start: Int64) throws -> [UnsafeMutablePointer<AVPacket>] {
            var pending: [UnsafeMutablePointer<AVPacket>] = []
            anchor = start
            guard let video = reader.videoStreamIndex, let packet else { return pending }
            var anchored = false
            // Keeps the packet; true once no later keyframe can still start at or before `start`.
            func take(_ source: UnsafeMutablePointer<AVPacket>) -> Bool {
                let isVideo = Int(source.pointee.stream_index) == video
                let stamp = Self.stamp(source, reader: reader)
                let decoded = source.pointee.dts != reel_av_nopts()
                    ? av_rescale_q(source.pointee.dts, reader.stream(video)?.pointee.time_base ?? BDMVPlaylistExporter.ticks, BDMVPlaylistExporter.ticks)
                    : stamp
                var done = false
                if isVideo, source.pointee.flags & AV_PKT_FLAG_KEY != 0, let stamp, stamp <= start || !anchored {
                    anchor = stamp
                    anchored = true
                    done = stamp > start
                } else if anchored, isVideo, let decoded, decoded > start {
                    done = true
                }
                if let copy = av_packet_alloc() {
                    av_packet_move_ref(copy, source)
                    pending.append(copy)
                }
                return done
            }
            if start > 0 {
                let buffered = try reader.seekVerified(toKeyframe: MediaTime(value: start, timeBaseNum: 1, timeBaseDen: 90_000))
                for item in buffered where item.reference(into: packet) >= 0 {
                    if take(packet) { return pending }
                }
            }
            while true {
                try Task.checkCancellation()
                let status = try reader.readFrame(into: packet)
                if status == reel_averror_eof() { return pending }
                if status == reel_averror_eagain() { continue }
                try FFmpegError.check(status, "read Blu-ray packet")
                if take(packet) { return pending }
            }
        }

        /// Writes `packet` when it belongs to the export window. Returns false when it was skipped.
        @discardableResult
        private mutating func handle(_ packet: UnsafeMutablePointer<AVPacket>, primary: Int, end: Int64, finalEnd: Bool) throws -> Bool {
            let index = Int(packet.pointee.stream_index)
            guard let route = outputs[index], let stamp = Self.stamp(packet, reader: reader), stamp >= anchor else { return false }
            if !finalEnd, index != primary, stamp >= end { return false }
            let nopts = reel_av_nopts()
            switch route.lane {
            case .copy:
                try write(packet, source: index)
            case .lpcm(let width):
                guard let channels = reader.stream(index)?.pointee.codecpar.pointee.ch_layout.nb_channels,
                      let bytes = Self.repackLPCM(packet, bytesPerSample: width, channels: Int(channels)) else { return false }
                try write(bytes: bytes, from: packet, source: index, pts: packet.pointee.pts, dts: packet.pointee.dts)
            case .pgs:
                let bytes = Array(UnsafeBufferPointer(start: packet.pointee.data, count: Int(packet.pointee.size)))
                guard let first = bytes.first else { return false }
                if first == 0x16, let open = displaySets[index], !open.bytes.isEmpty {
                    try write(bytes: open.bytes, from: nil, source: index, pts: open.pts, dts: open.dts)
                    displaySets[index] = nil
                }
                var set = displaySets[index] ?? (
                    bytes: [], pts: packet.pointee.pts, dts: packet.pointee.dts != nopts ? packet.pointee.dts : packet.pointee.pts
                )
                set.bytes += bytes
                if Self.endsDisplaySet(bytes) {
                    try write(bytes: set.bytes, from: nil, source: index, pts: set.pts, dts: set.dts)
                    displaySets[index] = nil
                } else {
                    displaySets[index] = set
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
            if let source { av_packet_copy_props(made, source) }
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
            let shift = av_rescale_q(anchor, BDMVPlaylistExporter.ticks, sourceBase)
            let nopts = reel_av_nopts()
            if packet.pointee.pts != nopts { packet.pointee.pts -= shift }
            if packet.pointee.dts != nopts { packet.pointee.dts -= shift }
            packet.pointee.stream_index = Int32(route.index)
            packet.pointee.pos = -1
            av_packet_rescale_ts(packet, sourceBase, destination.pointee.time_base)
            if packet.pointee.dts == nopts, packet.pointee.pts != nopts { packet.pointee.dts = packet.pointee.pts }
            if packet.pointee.dts != nopts {
                if let previous = lastDTS[route.index], packet.pointee.dts <= previous { packet.pointee.dts = previous + 1 }
                if packet.pointee.pts != nopts, packet.pointee.pts < packet.pointee.dts { packet.pointee.pts = packet.pointee.dts }
                lastDTS[route.index] = packet.pointee.dts
            }
            try FFmpegError.check(av_interleaved_write_frame(output, packet), "write Blu-ray stream copy")
        }

        private func attachChapters(_ chapters: [BDMVChapterInfo]) throws {
            guard !chapters.isEmpty,
                  let storage = av_calloc(chapters.count, MemoryLayout<UnsafeMutablePointer<AVChapter>?>.size) else { return }
            let list = storage.assumingMemoryBound(to: UnsafeMutablePointer<AVChapter>?.self)
            output.pointee.chapters = list
            output.pointee.nb_chapters = 0
            for (index, chapter) in chapters.enumerated() {
                guard let memory = av_mallocz(MemoryLayout<AVChapter>.size) else {
                    throw FFmpegError(code: reel_averror(ENOMEM), operation: "allocate Blu-ray export chapter")
                }
                let item = memory.assumingMemoryBound(to: AVChapter.self)
                let begin = index == 0 ? 0 : max(0, chapter.startTime.rawPTS - anchor)
                item.pointee.id = Int64(index + 1)
                item.pointee.time_base = BDMVPlaylistExporter.ticks
                item.pointee.start = begin
                item.pointee.end = max(begin, chapter.startTime.rawPTS + chapter.duration.rawPTS - anchor)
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

        static func endsDisplaySet(_ bytes: [UInt8]) -> Bool {
            var offset = 0
            while offset + 3 <= bytes.count {
                if bytes[offset] == 0x80 { return true }
                offset += 3 + (Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]))
            }
            return false
        }

        /// Blu-ray LPCM to interleaved big-endian PCM in FFmpeg channel order, from the packet header.
        static func repackLPCM(_ packet: UnsafePointer<AVPacket>, bytesPerSample width: Int, channels: Int) -> [UInt8]? {
            let size = Int(packet.pointee.size)
            guard size > 4, let data = packet.pointee.data else { return nil }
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
