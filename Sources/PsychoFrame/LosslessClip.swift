import CoreMedia
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

extension PsychoFrameTools {
    /// Packet copy cannot invent a keyframe at A. Matroska retains the preceding keyframe
    /// and its dependencies. Choose an indexed keyframe for an exact start. Reordered
    /// video can also need a reference picture just beyond B.
    @concurrent
    public static func exportLosslessClip(
        from source: MediaSource, range: PlaybackRange, to destinationURL: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        try range.validate()
        let url = try source.url
        let ext = destinationURL.pathExtension.lowercased()
        guard destinationURL.isFileURL, !destinationURL.hasDirectoryPath,
              destinationURL.standardizedFileURL != url.standardizedFileURL else {
            throw ClipExportError.invalidDestination("Expected a new local file")
        }
        guard let start = MediaTime(range.start.cmTime), let end = MediaTime(range.end.cmTime), end > start else {
            throw ClipExportError.invalidRange
        }
        progress?(0)
        try Task.checkCancellation()
        if case .file = source, ClipExporter.outputFileType(for: url) != nil, ClipExporter.outputFileType(for: destinationURL) != nil {
            _ = try await ClipExporter.export(source: url, range: start...end, to: destinationURL)
        } else {
            guard ["mkv", "mov", "mp4"].contains(ext) else { throw ClipExportError.unsupportedFormat(ext) }
            let files = FileManager.default
            let destPath = destinationURL.path(percentEncoded: false)
            guard !files.fileExists(atPath: destPath) else {
                throw ClipExportError.destinationExists(destPath)
            }
            let folder = destinationURL.deletingLastPathComponent()
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let stage = folder.appending(path: ".clip-\(UUID().uuidString).\(ext)")
            defer { try? files.removeItem(at: stage) }
            try await withReader(source) { reader in
                try copyPackets(reader, start: start, end: end, to: stage, progress: progress)
            }
            try Task.checkCancellation()
            try files.moveItem(at: stage, to: destinationURL)
        }
        progress?(1)
    }

    private static func copyPackets(
        _ reader: ReelEngine.MediaSource, start: MediaTime, end: MediaTime, to url: URL,
        progress: (@Sendable (Double) -> Void)?
    ) throws {
        guard let input = reader.formatContext, let primary = reader.videoStreamIndex ?? reader.audioStreamIndex,
              let main = reader.stream(primary) else { throw EngineError.noPlayableStream }
        let base = main.pointee.time_base
        guard base.num > 0, base.den > 0 else { throw EngineError.noPlayableStream }
        let origin = main.pointee.start_time == reel_av_nopts()
            ? reader.startTime ?? .zero
            : MediaTime(value: main.pointee.start_time, timeBaseNum: base.num, timeBaseDen: base.den)
        let lower = origin + start
        let upper = origin + end
        var output: UnsafeMutablePointer<AVFormatContext>?
        let path = url.path(percentEncoded: false)
        try FFmpegError.check(avformat_alloc_output_context2(&output, nil, nil, path), "allocate clip muxer")
        guard let output else { throw ClipExportError.unsupportedFormat(url.pathExtension) }
        defer { avformat_free_context(output) }
        try FFmpegError.check(av_dict_copy(&output.pointee.metadata, input.pointee.metadata, 0), "container metadata")
        for index in 0..<reader.streamCount {
            guard let source = reader.stream(index), let sourceCodecPar = source.pointee.codecpar,
                  let dest = avformat_new_stream(output, nil) else {
                throw ClipExportError.exportFailed("Cannot copy stream \(index)")
            }
            try FFmpegError.check(avcodec_parameters_copy(dest.pointee.codecpar, sourceCodecPar), "copy codec")
            dest.pointee.codecpar.pointee.codec_tag = 0
            dest.pointee.time_base = source.pointee.time_base
            dest.pointee.disposition = source.pointee.disposition
            dest.pointee.avg_frame_rate = source.pointee.avg_frame_rate
            try FFmpegError.check(av_dict_copy(&dest.pointee.metadata, source.pointee.metadata, 0), "stream metadata")
            av_dict_set(&dest.pointee.metadata, "DURATION", nil, 0)
        }
        try FFmpegError.check(avio_open(&output.pointee.pb, path, AVIO_FLAG_WRITE), "open clip")
        defer { if output.pointee.pb != nil { avio_closep(&output.pointee.pb) } }
        try FFmpegError.check(avformat_write_header(output, nil), "clip header")
        var owned = av_packet_alloc()
        defer { av_packet_free(&owned) }
        guard let packet = owned else { throw ClipExportError.exportFailed("Packet allocation failed") }
        try reader.seek(toKeyframe: lower)
        var anchor: MediaTime? = reader.videoStreamIndex == nil ? lower : nil
        var written = false
        var lastProgress = 0.0
        let references = PendingReferences()
        while true {
            try Task.checkCancellation()
            let status = try reader.readFrame(into: packet)
            if status == reel_averror_eof() { break }
            if status == reel_averror_eagain() { continue }
            try FFmpegError.check(status, "clip packet")
            defer { av_packet_unref(packet) }
            let index = Int(packet.pointee.stream_index)
            guard index >= 0, index < Int(output.pointee.nb_streams),
                  let stream = reader.stream(index), let dest = output.pointee.streams[index] else { continue }
            let tb = stream.pointee.time_base
            guard tb.num > 0, tb.den > 0 else { continue }
            let stamp = packet.pointee.pts == reel_av_nopts() ? packet.pointee.dts : packet.pointee.pts
            guard stamp != reel_av_nopts() else { continue }
            let time = MediaTime(value: stamp, timeBaseNum: tb.num, timeBaseDen: tb.den)
            if index == primary {
                let key = packet.pointee.flags & AV_PKT_FLAG_KEY != 0
                if time >= upper, key || reader.videoStreamIndex == nil { break }
                if anchor == nil, key { anchor = time }
                if let progress {
                    let value = min(0.999, (time - lower).seconds / (end - start).seconds)
                    if value >= lastProgress + 0.01 { progress(value); lastProgress = value }
                }
            }
            guard let anchor, time >= anchor else { continue }
            if time >= upper {
                // Decode order can place a future reference before an in-range B-frame.
                // Keep it only if the following video packet actually needs it.
                if stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO,
                   packet.pointee.flags & AV_PKT_FLAG_KEY == 0, packet.pointee.dts != reel_av_nopts(),
                   packet.pointee.dts < upper.value(timeBaseNum: tb.num, timeBaseDen: tb.den) {
                    try references.hold(packet, index: index)
                }
                continue
            }
            let offset = anchor.value(timeBaseNum: tb.num, timeBaseDen: tb.den)
            func write(_ value: UnsafeMutablePointer<AVPacket>) throws {
                if value.pointee.pts != reel_av_nopts() { value.pointee.pts -= offset }
                if value.pointee.dts != reel_av_nopts() { value.pointee.dts -= offset }
                value.pointee.pos = -1
                av_packet_rescale_ts(value, tb, dest.pointee.time_base)
                try FFmpegError.check(av_interleaved_write_frame(output, value), "write stream copy")
            }
            try references.flush(index, write: write)
            try write(packet)
            if index == primary, time >= lower { written = true }
        }
        guard written else { throw ClipExportError.invalidRange }
        try FFmpegError.check(av_write_trailer(output), "clip trailer")
        try FFmpegError.check(avio_closep(&output.pointee.pb), "finish clip")
    }
}

/// Holds packet references only across the decoder reorder window at the cut.
private final class PendingReferences {
    private var packets: [Int: [UnsafeMutablePointer<AVPacket>]] = [:]

    func hold(_ packet: UnsafeMutablePointer<AVPacket>, index: Int) throws {
        guard let copy = av_packet_clone(packet) else { throw ClipExportError.exportFailed("Packet reference") }
        packets[index, default: []].append(copy)
    }

    func flush(_ index: Int, write: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        guard let pending = packets.removeValue(forKey: index) else { return }
        defer { release(pending) }
        for packet in pending { try write(packet) }
    }

    private func release(_ pending: [UnsafeMutablePointer<AVPacket>]) {
        for packet in pending {
            var owned = Optional(packet)
            av_packet_free(&owned)
        }
    }

    deinit {
        for pending in packets.values { release(pending) }
    }
}
