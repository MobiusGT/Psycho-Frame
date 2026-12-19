import CoreMedia
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

/// A square, tightly packed 8-bit luma sample from an off-clock decode.
public struct LumaThumbnail: Sendable, Hashable {
    /// Presentation ordinal in the source index.
    public let frameIndex: Int?
    /// Exact normalized picture timestamp, retaining the stream origin.
    public let pts: RationalTime
    /// Number of samples per row.
    public let width: Int
    /// Number of rows.
    public let height: Int
    /// Row-major Y samples in the original signal range.
    public let yBytes: [UInt8]
    /// Source, stream, decoder and timing evidence for this picture.
    public let identity: FrameIdentity?
}

extension PsychoFrameTools {
    /// Returns consecutive pictures centered on the nearest normalized timestamp.
    /// The window shifts inward at either edge and shortens only for shorter sources.
    /// Accepts files, selected DVD titles in GPL builds and spliced Blu-ray playlists.
    @concurrent
    public static func extractLumaThumbnails(
        source: MediaSource, around time: RationalTime, frameCount: Int, size: Int = 32
    ) async throws -> [LumaThumbnail] {
        try Task.checkCancellation()
        guard frameCount > 0, (1...512).contains(size), time.cmTime.isNumeric else {
            throw TimelineError.invalidArgument
        }
        let video = try await AlignmentVideo(source)
        guard let center = video.index.match(pts: time, policy: .nearest) else { throw FrameExtractionError.outOfRange }
        let count = min(frameCount, video.index.count)
        let start = min(max(0, center.frameIndex - count / 2), video.index.count - count)
        return try await video.thumbnails(start..<(start + count), size: size)
    }
}

// A solve shares one presentation index and source identity across all its windows.
struct AlignmentVideo: Sendable {
    let source: MediaSource
    let index: VideoPacketIndex
    let sourceID = UUID()
    let duration: Double

    init(_ source: MediaSource) async throws {
        self.source = source
        index = try await VideoPacketIndexer.index(source)
        guard let last = index.entries.last else { throw EngineError.noPlayableStream }
        duration = index.rationalTime(for: last).cmTime.seconds
            + RationalTime(rawPTS: max(1, last.duration), timebase: index.timebase).cmTime.seconds
    }

    func thumbnails(_ range: Range<Int>, size: Int) async throws -> [LumaThumbnail] {
        try Task.checkCancellation()
        let timeline = try source.resolveOpenTarget().inputFormat?.playItems
        return try await PsychoFrameTools.withReader(source) { input in
            let reader = try OfflineVideoReader(input, keyframesOnly: false, grain: .bypass)
            let first = index.entries[range.lowerBound]
            var ordinal = 0
            if let key = index.nearestKeyframe(toPTS: first.pts), key.frameIndex > 0,
               key.timestampProvenance == .pts, let time = MediaTime(index.rationalTime(for: key).rawCMTime) {
                try reader.reader.seek(toKeyframe: time)
                avcodec_flush_buffers(reader.context)
                ordinal = key.frameIndex
            }
            var result: [LumaThumbnail] = []
            let decoderID = UUID()
            try decode(reader) { frame in
                let raw = frame.best_effort_timestamp
                if raw != reel_av_nopts(), index.entry(atFrameIndex: ordinal)?.pts != raw,
                   let entry = index.nearestFrame(toPTS: raw), entry.pts == raw {
                    ordinal = entry.frameIndex
                }
                defer { ordinal += 1 }
                if ordinal < range.lowerBound { return true }
                guard ordinal == range.lowerBound + result.count else { throw FrameExtractionError.outOfRange }
                let entry = index.entries[ordinal]
                let pts = index.rationalTime(for: entry)
                let ticks = av_rescale_q(pts.normalizedPTS, reader.stream.pointee.time_base, .init(num: 1, den: 90_000))
                let exact = entry.timestampProvenance == .pts
                let identity = FrameIdentity(
                    sourceID: sourceID, streamIndex: Int(reader.stream.pointee.index),
                    bdmvSegmentOccurrence: timeline?.segmentIndex(at: ticks),
                    originalPTS: exact ? .init(rawPTS: entry.pts, timebase: index.timebase) : nil,
                    originalDTS: .init(rawPTS: entry.dts, timebase: index.timebase),
                    originalDuration: .init(rawPTS: entry.duration, timebase: index.timebase),
                    normalizedTimelinePTS: pts, presentationIndex: ordinal, decoderInstanceID: decoderID,
                    decodePath: .offClockSoftware, timestampProvenance: entry.timestampProvenance,
                    timingConfidence: exact ? .exact : .estimated)
                result.append(.init(frameIndex: ordinal, pts: pts, width: size, height: size,
                                    yBytes: try luma(frame, size: size), identity: identity))
                return ordinal + 1 < range.upperBound
            }
            try Task.checkCancellation()
            guard result.count == range.count else { throw FrameExtractionError.outOfRange }
            return result
        }
    }

    private func decode(_ reader: OfflineVideoReader, consume: (AVFrame) throws -> Bool) throws {
        var storage = av_packet_alloc()
        defer { av_packet_free(&storage) }
        guard let packet = storage else { throw EngineError.decoderFailed("Luma packet allocation") }
        let picture = try Picture()
        while true {
            try Task.checkCancellation()
            let status = avcodec_receive_frame(reader.context, picture.frame)
            if status == reel_averror_eof() { return }
            if status == reel_averror_eagain() {
                defer { av_packet_unref(packet) }
                let read = try reader.reader.readFrame(into: packet)
                let end = read == reel_averror_eof()
                if !end {
                    try FFmpegError.check(read, "read luma packet")
                    guard packet.pointee.stream_index == reader.stream.pointee.index else { continue }
                }
                try FFmpegError.check(avcodec_send_packet(reader.context, end ? nil : packet), "send luma packet")
            } else {
                try FFmpegError.check(status, "receive luma picture")
                defer { av_frame_unref(picture.frame) }
                if try !autoreleasepool(invoking: { try consume(picture.frame.pointee) }) { return }
            }
        }
    }

    // Sample up to sixteen evenly distributed points per cell, independent of source resolution.
    private func luma(_ frame: AVFrame, size: Int) throws -> [UInt8] {
        guard let plane = frame.data.0, frame.width > 0, frame.height > 0,
              let format = av_pix_fmt_desc_get(AVPixelFormat(rawValue: frame.format))?.pointee,
              format.flags & UInt64(AV_PIX_FMT_FLAG_RGB | AV_PIX_FMT_FLAG_PAL | AV_PIX_FMT_FLAG_BITSTREAM) == 0,
              format.comp.0.plane == 0, (8...16).contains(format.comp.0.depth) else {
            throw EngineError.decoderFailed("Expected an integer Y plane")
        }
        let component = format.comp.0
        let step = Int(component.step)
        let shift = Int(component.depth + component.shift - 8)
        let bigEndian = format.flags & UInt64(AV_PIX_FMT_FLAG_BE) != 0
        let highByte = component.depth > 8 && !bigEndian ? 1 : 0
        let width = Int(frame.width)
        let height = Int(frame.height)
        let samples = max(1, min(4, min(width, height) / size))
        let grid = size * samples
        let columns = (0..<grid).map { (2 * $0 + 1) * width / (2 * grid) * step + Int(component.offset) }
        var bytes = [UInt8](repeating: 0, count: size * size)
        for y in 0..<size {
            var sums = [Int](repeating: 0, count: size)
            for line in (y * samples)..<((y + 1) * samples) {
                let row = plane.advanced(by: ((2 * line + 1) * height / (2 * grid)) * Int(frame.linesize.0))
                for x in columns.indices {
                    let offset = columns[x]
                    let value: Int
                    if shift == 0 || shift == 8 {
                        value = Int(row[offset + highByte])
                    } else {
                        let word = UnsafeRawPointer(row + offset).loadUnaligned(as: UInt16.self)
                        value = Int(bigEndian ? word.bigEndian : word.littleEndian) >> shift
                    }
                    sums[x / samples] += value
                }
            }
            for x in 0..<size { bytes[y * size + x] = UInt8(clamping: sums[x] / (samples * samples)) }
        }
        return bytes
    }
}
