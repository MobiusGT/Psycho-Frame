import CReelDeps
import Foundation
import ReelCore

/// One PlayItem of a Blu-ray playlist: a clip and the window of it that plays, in 90 kHz clip time.
package struct PlayItemSegment: Sendable, Hashable {
    package let clipURL: URL
    package let inTime: Int64
    package let outTime: Int64
    /// The clip's first presentation time from its `.clpi` SequenceInfo, when known.
    package let clipStartTime: Int64?

    package init(clipURL: URL, inTime: Int64, outTime: Int64, clipStartTime: Int64? = nil) {
        self.clipURL = clipURL
        self.inTime = inTime
        self.outTime = outTime
        self.clipStartTime = clipStartTime
    }

    package var duration: Int64 { max(0, outTime - inTime) }
}

/// A Blu-ray playlist as one timeline: PlayItems back to back from zero, 90 kHz.
package struct PlayItemTimeline: Sendable, Hashable {
    package let segments: [PlayItemSegment]
    /// ISO 639-2 codes from the playlist STN table, keyed by PID (`AVStream.id`).
    package let languages: [Int: String]
    /// Chapter starts on the playlist timeline, 90 kHz, ascending.
    package let chapters: [Int64]
    /// Where each segment starts on the playlist timeline.
    package let offsets: [Int64]
    package let duration: Int64

    package init(segments: [PlayItemSegment], languages: [Int: String] = [:], chapters: [Int64] = []) {
        self.segments = segments
        self.languages = languages
        self.chapters = chapters
        var offsets: [Int64] = []
        var total: Int64 = 0
        for segment in segments {
            offsets.append(total)
            total += segment.duration
        }
        self.offsets = offsets
        duration = total
    }

    /// The segment that plays at `time` (90 kHz playlist time), clamped to the first and last.
    package func segmentIndex(at time: Int64) -> Int {
        guard !segments.isEmpty else { return 0 }
        var low = 0
        var high = segments.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if offsets[mid] <= time { low = mid } else { high = mid - 1 }
        }
        return low
    }
}

extension MediaSource {
    /// `av_read_frame` on the format context, or for a Blu-ray playlist the next spliced and
    /// rebased packet. Returns an FFmpeg status (`AVERROR_EOF` at the end).
    package func readFrame(into packet: UnsafeMutablePointer<AVPacket>) throws -> Int32 {
        guard playItems != nil else {
            guard let context = formatContext else { throw EngineError.notOpen }
            return av_read_frame(context, packet)
        }
        guard let next = try readPacket() else { return reel_averror_eof() }
        return next.reference(into: packet)
    }

    /// True when this source reads a Blu-ray playlist clip by clip.
    package var readsPlayItems: Bool { playItems != nil }

    /// Shared PIDs (TrueHD and its AC-3 core) have only one packet destination.
    package func mapsPlayItemStream(_ stream: UnsafePointer<AVStream>) -> Bool {
        playItems?.streamByPID[stream.pointee.id] == Int(stream.pointee.index)
    }
}

extension Packet {
    /// References this packet's payload and properties into `packet`, for stream copy.
    package func reference(into packet: UnsafeMutablePointer<AVPacket>) -> Int32 {
        av_packet_ref(packet, avPacket)
    }
}

/// Reads a playlist's clips in order as one stream of packets on the timeline of the first clip's
/// streams. Each clip gets its own `mpegts` context (with the 256 KiB coalescing reader on a mounted
/// share); packets are mapped to the first clip's streams by PID and rebased to playlist time.
final class PlayItemSplicer {
    /// Seek this far before a PlayItem's in time: `mpegts` seeks by DTS and would skip the IDR.
    static let leadIn: Int64 = 180_000
    /// Keep reading this far past an out time for audio muxed after the last video packet.
    static let tailMargin: Int64 = 90_000
    private static let ticks = AVRational(num: 1, den: 90_000)

    let timeline: PlayItemTimeline
    let totalBytes: Int64
    private let primary: UnsafeMutablePointer<AVFormatContext>
    private let interrupt: ReadInterrupt?
    private let mountedShare: Bool
    fileprivate let streamByPID: [Int32: Int]
    private let videoIndex: Int?
    private let audioIndices: Set<Int>

    private var item = -1
    private var context: UnsafeMutablePointer<AVFormatContext>?
    private var contextURL: URL?
    private var bufferedInput: BufferedFileInput?
    private var awaitingStart = true
    private var finished = false
    private var held: [UnsafeMutablePointer<AVPacket>] = []
    private var ready: [UnsafeMutablePointer<AVPacket>] = []
    private var lastAudioDTS: [Int: Int64] = [:]

    init(timeline: PlayItemTimeline, primary: UnsafeMutablePointer<AVFormatContext>, interrupt: ReadInterrupt?, mountedShare: Bool) {
        self.timeline = timeline
        self.primary = primary
        self.interrupt = interrupt
        self.mountedShare = mountedShare
        var byPID: [Int32: Int] = [:]
        var video: Int?
        var audio: Set<Int> = []
        for index in 0..<Int(primary.pointee.nb_streams) {
            guard let stream = primary.pointee.streams[index] else { continue }
            if byPID[stream.pointee.id] == nil || stream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_TRUEHD {
                byPID[stream.pointee.id] = index
            }
            switch stream.pointee.codecpar.pointee.codec_type {
            case AVMEDIA_TYPE_VIDEO where (stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC) == 0:
                video = video ?? index
            case AVMEDIA_TYPE_AUDIO:
                audio.insert(index)
            default:
                break
            }
        }
        streamByPID = byPID
        videoIndex = video
        audioIndices = audio
        let clips = Set(timeline.segments.map(\.clipURL))
        totalBytes = clips.reduce(Int64(0)) { total, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + Int64(size)
        }
        // The probe packets of the first clip are never read from this context.
        avformat_flush(primary)
        describeTimeline()
    }

    deinit {
        discardQueued()
        closeContext()
    }

    /// The byte position in the current clip, tagged with the PlayItem so positions stay unique.
    var readPosition: Int64? {
        guard let pb = context?.pointee.pb else { return nil }
        return (Int64(max(0, item)) << 40) | avio_tell(pb)
    }

    /// Fills `packet` with the next playlist packet, mapped to the first clip's streams. Returns 0,
    /// `AVERROR_EOF` after the last PlayItem, or a read error.
    func read(into packet: UnsafeMutablePointer<AVPacket>) throws -> Int32 {
        while true {
            if interrupt?.shouldInterrupt() == true { return FFmpegError.exitCode }
            if finished { return reel_averror_eof() }
            if !ready.isEmpty {
                var next: UnsafeMutablePointer<AVPacket>? = ready.removeFirst()
                av_packet_move_ref(packet, next)
                av_packet_free(&next)
                return 0
            }
            if item < 0 {
                guard let first = timeline.segments.first else { return reel_averror_eof() }
                try enter(0, at: first.inTime)
            }
            guard let context else { return reel_averror_eof() }
            let status = av_read_frame(context, packet)
            if status == reel_averror_eagain() { continue }
            if status < 0 {
                let error = FFmpegError(code: status, operation: "av_read_frame")
                let ended = error.isEndOfFile
                    || (!error.isReadError && !error.isInterrupted && context.pointee.pb.map { avio_feof($0) != 0 } == true)
                guard ended else { return status }
                guard try advance() else { return reel_averror_eof() }
                continue
            }
            switch try admit(packet, from: context) {
            case .keep:
                return 0
            case .skip:
                av_packet_unref(packet)
            case .itemEnded:
                av_packet_unref(packet)
                guard try advance() else { return reel_averror_eof() }
            }
        }
    }

    /// Positions reading so the packets at or before `timestamp` (in the time base of the first
    /// clip's stream `streamIndex`) come next, in the PlayItem that plays then.
    func seek(to timestamp: Int64, streamIndex: Int) throws {
        let timeBase = streamIndex >= 0 && streamIndex < Int(primary.pointee.nb_streams)
            ? primary.pointee.streams[streamIndex]?.pointee.time_base ?? Self.ticks : Self.ticks
        let time = av_rescale_q(timestamp, timeBase, Self.ticks)
        let index = timeline.segmentIndex(at: time)
        guard index < timeline.segments.count else { return }
        let segment = timeline.segments[index]
        let raw = segment.inTime + min(max(time, 0) - timeline.offsets[index], segment.duration)
        try enter(index, at: raw)
    }

    func rewind() throws {
        guard let first = timeline.segments.first else { return }
        try enter(0, at: first.inTime)
    }

    // MARK: Splicing

    private enum Admission { case keep, skip, itemEnded }

    private func admit(_ packet: UnsafeMutablePointer<AVPacket>, from context: UnsafeMutablePointer<AVFormatContext>) throws -> Admission {
        let inner = Int(packet.pointee.stream_index)
        guard inner >= 0, inner < Int(context.pointee.nb_streams), let stream = context.pointee.streams[inner],
              let target = streamByPID[stream.pointee.id],
              let targetStream = primary.pointee.streams[target] else { return .skip }
        // FFmpeg can expose an AC-3 core on the TrueHD PID. Never feed it to the TrueHD decoder.
        if stream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_AC3,
           targetStream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_TRUEHD { return .skip }
        let segment = timeline.segments[item]
        let timeBase = stream.pointee.time_base
        let start = av_rescale_q(segment.inTime, Self.ticks, timeBase)
        let end = av_rescale_q(segment.outTime, Self.ticks, timeBase)
        let margin = av_rescale_q(Self.tailMargin, Self.ticks, timeBase)
        let nopts = reel_av_nopts()
        let pts = packet.pointee.pts
        let dts = packet.pointee.dts
        let stamp = pts != nopts ? pts : dts
        let decodeStamp = dts != nopts ? dts : pts
        if decodeStamp != nopts, decodeStamp >= end + margin { return .itemEnded }
        if stamp != nopts, stamp >= end { return .skip }

        let isVideo = target == videoIndex
        if !isVideo, stamp != nopts, stamp < start { return .skip }
        if isVideo, awaitingStart {
            // Hold the GOP that contains the in time: its keyframe can precede it.
            let isKey = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
            if isKey {
                Self.discard(&held)
            } else if held.isEmpty {
                return .skip
            }
            retime(packet, stream: stream, to: target, targetStream: targetStream)
            guard let copy = av_packet_alloc() else { throw FFmpegError(code: reel_averror(ENOMEM), operation: "hold Blu-ray packet") }
            av_packet_move_ref(copy, packet)
            held.append(copy)
            if stamp != nopts, stamp >= start {
                awaitingStart = false
                ready.append(contentsOf: held)
                held.removeAll()
            }
            return .skip
        }
        retime(packet, stream: stream, to: target, targetStream: targetStream)
        if audioIndices.contains(target), packet.pointee.dts != nopts {
            // Clips overlap at a splice: audio past the next in time was already played.
            if let last = lastAudioDTS[target], packet.pointee.dts <= last { return .skip }
            lastAudioDTS[target] = packet.pointee.dts
        }
        return .keep
    }

    /// Moves a packet from clip time to playlist time and onto the first clip's stream.
    private func retime(
        _ packet: UnsafeMutablePointer<AVPacket>,
        stream: UnsafeMutablePointer<AVStream>,
        to target: Int,
        targetStream: UnsafeMutablePointer<AVStream>
    ) {
        let segment = timeline.segments[item]
        let delta = av_rescale_q(timeline.offsets[item] - segment.inTime, Self.ticks, stream.pointee.time_base)
        let nopts = reel_av_nopts()
        if packet.pointee.pts != nopts { packet.pointee.pts += delta }
        if packet.pointee.dts != nopts { packet.pointee.dts += delta }
        if av_cmp_q(stream.pointee.time_base, targetStream.pointee.time_base) != 0 {
            av_packet_rescale_ts(packet, stream.pointee.time_base, targetStream.pointee.time_base)
        }
        packet.pointee.stream_index = Int32(target)
        if packet.pointee.pos >= 0 { packet.pointee.pos |= Int64(item) << 40 }
    }

    private func advance() throws -> Bool {
        let next = item + 1
        guard next < timeline.segments.count else {
            discardQueued()
            closeContext()
            finished = true
            return false
        }
        try enter(next, at: timeline.segments[next].inTime, advancing: true)
        return true
    }

    /// Opens (or reuses) the clip of PlayItem `index` and seeks it to `raw`, clip time. Entering
    /// at the in time seeks `leadIn` earlier so the GOP holding the first frame is read whole.
    private func enter(_ index: Int, at raw: Int64, advancing: Bool = false) throws {
        if interrupt?.shouldInterrupt() == true { throw FFmpegError(code: FFmpegError.exitCode, operation: "enter PlayItem") }
        discardQueued()
        if !advancing { lastAudioDTS.removeAll() }
        awaitingStart = true
        finished = false
        let segment = timeline.segments[index]
        let fresh = context == nil || contextURL != segment.clipURL
        if fresh { try open(segment.clipURL) }
        item = index
        let target = raw <= segment.inTime ? raw - Self.leadIn : raw
        if fresh, let clipStart = segment.clipStartTime, target <= clipStart { return }
        try seekContext(to: target)
    }

    private func seekContext(to target: Int64) throws {
        guard let context else { return }
        var streamIndex: Int32 = -1
        for index in 0..<Int(context.pointee.nb_streams) {
            guard let stream = context.pointee.streams[index], let mapped = streamByPID[stream.pointee.id] else { continue }
            if mapped == videoIndex || streamIndex < 0 { streamIndex = Int32(index) }
            if mapped == videoIndex { break }
        }
        let timestamp: Int64
        if streamIndex >= 0, let stream = context.pointee.streams[Int(streamIndex)] {
            timestamp = av_rescale_q(target, Self.ticks, stream.pointee.time_base)
        } else {
            timestamp = av_rescale_q(target, Self.ticks, AVRational(num: 1, den: reel_av_time_base()))
        }
        if avformat_seek_file(context, streamIndex, Int64.min, timestamp, timestamp, AVSEEK_FLAG_BACKWARD) >= 0 { return }
        if av_seek_frame(context, streamIndex, timestamp, AVSEEK_FLAG_BACKWARD) >= 0 { return }
        try FFmpegError.check(avformat_seek_file(context, -1, Int64.min, 0, 0, AVSEEK_FLAG_BYTE), "rewind Blu-ray clip")
    }

    private func open(_ url: URL) throws {
        closeContext()
        guard let allocated = avformat_alloc_context() else {
            throw FFmpegError(code: reel_averror(ENOMEM), operation: "avformat_alloc_context")
        }
        if let interrupt { allocated.pointee.interrupt_callback = interrupt.callback }
        let path = url.path(percentEncoded: false)
        var input: BufferedFileInput?
        if mountedShare {
            input = BufferedFileInput(path: path, interrupt: allocated.pointee.interrupt_callback)
            allocated.pointee.pb = input?.buffer
        }
        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        // The streams come from the first clip; this context only needs its PMT.
        av_dict_set(&options, "probesize", "1000000", 0)
        // avformat_open_input frees a caller-allocated context when it fails.
        var opened: UnsafeMutablePointer<AVFormatContext>? = allocated
        let status = avformat_open_input(&opened, path, av_find_input_format("mpegts"), &options)
        guard status >= 0, let opened else {
            throw MediaSource.openError(
                code: status, operation: "avformat_open_input", url: url,
                interrupt: interrupt, format: "mpegts", forcedFormat: true
            )
        }
        context = opened
        contextURL = url
        bufferedInput = input
    }

    private func closeContext() {
        // The format closes before its custom pb is released.
        avformat_close_input(&context)
        bufferedInput = nil
        contextURL = nil
    }

    private func discardQueued() {
        Self.discard(&held)
        Self.discard(&ready)
    }

    private static func discard(_ packets: inout [UnsafeMutablePointer<AVPacket>]) {
        for packet in packets {
            var pointer: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&pointer)
        }
        packets.removeAll()
    }

    /// Gives the first clip's context the playlist's duration, start, STN languages and marks.
    private func describeTimeline() {
        let total = timeline.duration
        primary.pointee.start_time = 0
        primary.pointee.duration = av_rescale_q(total, Self.ticks, AVRational(num: 1, den: reel_av_time_base()))
        primary.pointee.duration_estimation_method = AVFMT_DURATION_FROM_STREAM
        for index in 0..<Int(primary.pointee.nb_streams) {
            guard let stream = primary.pointee.streams[index] else { continue }
            stream.pointee.start_time = 0
            stream.pointee.duration = av_rescale_q(total, Self.ticks, stream.pointee.time_base)
            if let language = timeline.languages[Int(stream.pointee.id)], !language.isEmpty {
                av_dict_set(&stream.pointee.metadata, "language", language, 0)
            }
        }
        let marks = timeline.chapters.filter { $0 >= 0 && $0 < max(total, 1) }
        guard primary.pointee.nb_chapters == 0, !marks.isEmpty,
              let storage = av_calloc(marks.count, MemoryLayout<UnsafeMutablePointer<AVChapter>?>.size) else { return }
        let chapters = storage.assumingMemoryBound(to: UnsafeMutablePointer<AVChapter>?.self)
        primary.pointee.chapters = chapters
        for (index, start) in marks.enumerated() {
            guard let memory = av_mallocz(MemoryLayout<AVChapter>.size) else { break }
            let chapter = memory.assumingMemoryBound(to: AVChapter.self)
            chapter.pointee.id = Int64(index + 1)
            chapter.pointee.time_base = Self.ticks
            chapter.pointee.start = start
            chapter.pointee.end = index + 1 < marks.count ? marks[index + 1] : total
            av_dict_set(&chapter.pointee.metadata, "title", "Chapter \(index + 1)", 0)
            chapters[index] = chapter
            primary.pointee.nb_chapters = UInt32(index + 1)
        }
    }
}
