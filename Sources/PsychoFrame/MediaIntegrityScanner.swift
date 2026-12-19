import CReelDeps
import Foundation
import ReelCore
import ReelEngine

// Preserve the selection without resolving or opening a disc during serialization.
private enum StoredSelection: Codable {
    case file(URL)
    case dvdTitle(folderURL: URL, titleIndex: Int, angle: Int)
    case bdmvPlaylist(folderURL: URL, playlistID: Int, angle: Int)
}

extension MediaSource: Codable {
    /// Encodes the source URL and any selected title, playlist and angle.
    public func encode(to encoder: Encoder) throws {
        let selection: StoredSelection = switch self {
        case .file(let url): .file(url)
        case .dvdTitle(let url, let title, let angle): .dvdTitle(folderURL: url, titleIndex: title, angle: angle)
        case .bdmvPlaylist(let url, let id, let angle): .bdmvPlaylist(folderURL: url, playlistID: id, angle: angle)
        }
        try selection.encode(to: encoder)
    }

    /// Restores a selection without probing its media.
    public init(from decoder: Decoder) throws {
        self = switch try StoredSelection(from: decoder) {
        case .file(let url): .file(url)
        case .dvdTitle(let url, let title, let angle): .dvdTitle(folderURL: url, titleIndex: title, angle: angle)
        case .bdmvPlaylist(let url, let id, let angle): .bdmvPlaylist(folderURL: url, playlistID: id, angle: angle)
        }
    }
}

func analysisProvenance(
    _ source: MediaSource, operation: String, time: RationalTime = .init(milliseconds: 0),
    revision: String? = nil, stream: Int = -1, identity: FrameIdentity? = nil,
    decode: ProcessingDecode? = nil, color: ColorMetadataProvenance = .init()
) -> ProcessingProvenance {
    let anchor = identity ?? FrameIdentity(sourceID: UUID(), streamIndex: stream, normalizedTimelinePTS: time,
                                           decodePath: .offClockSoftware, timestampProvenance: .synthesized,
                                           timingConfidence: .uncertain)
    return ProcessingProvenance(
        source: .init(streamID: stream < 0 ? operation : String(stream),
                      fingerprint: revision ?? MediaSourceFingerprint.key(source), identity: anchor),
        decode: decode ?? .init(path: .offClockSoftware, pixelFormat: "no pixels", bitDepth: 0, av1FilmGrainApplied: false),
        color: color, precision: .init(intermediateFormat: decode?.pixelFormat ?? "packets",
                                       outputFormat: operation),
        environment: .init(renderer: "off-clock"))
}

/// Scope of a playback-independent integrity scan.
public enum MediaIntegrityScanMode: String, Sendable, Hashable, Codable {
    /// Inspect packet timing and flags on every stream.
    case demuxOnly
    /// Also decode audio and video, including delayed output at end of stream.
    case demuxAndDecode
}

/// Evidence observed during demux or decode.
public enum MediaIntegrityIssueKind: String, Sendable, Hashable, Codable {
    /// Decode time moved backwards.
    case nonMonotonicDTS
    /// Presentation time moved backwards in packet order.
    case nonMonotonicPTS
    /// The next decode timestamp is later than the expected packet boundary.
    case timestampDiscontinuity
    /// No presentation timestamp was supplied.
    case missingPTS
    /// No decode timestamp was supplied.
    case missingDTS
    /// The demuxer marked the packet corrupt.
    case corruptPacket
    /// No compressed bytes were present.
    case emptyPacket
    /// Decoder initialization, submission or retrieval failed.
    case decodeError
    /// The decoder marked a frame corrupt or reported concealed errors.
    case corruptDecodedFrame
    /// Presentation coverage differs from the declared stream length.
    case streamDurationMismatch
}

/// Impact of a scan finding.
public enum MediaIntegritySeverity: String, Sendable, Hashable, Codable {
    /// Informational evidence, including expected video reordering.
    case info
    /// A timing or completeness anomaly requiring review.
    case warning
    /// Definite corruption or failed decoding.
    case error
}

/// A single observation in a stream's packet sequence.
public struct MediaIntegrityIssue: Sendable, Hashable, Codable {
    /// Observed anomaly.
    public let kind: MediaIntegrityIssueKind
    /// Estimated impact.
    public let severity: MediaIntegritySeverity
    /// Demuxer stream number.
    public let streamIndex: Int
    /// FFmpeg media type name.
    public let mediaType: String
    /// Zero-based packet ordinal within this stream, or the packet count at EOF.
    public let packetIndex: Int
    /// Presentation time when available.
    public let pts: RationalTime?
    /// Decode time when available.
    public let dts: RationalTime?
    /// Reference time or duration for timing comparisons.
    public let expectedTime: RationalTime?
    /// Signed actual minus expected time in seconds.
    public let deltaSeconds: Double?
    /// Diagnostic description.
    public let detail: String
}

/// Per-stream totals, including issues beyond the detail retention limit.
public struct MediaIntegrityStreamSummary: Sendable, Hashable, Codable {
    /// Demuxer stream number.
    public let streamIndex: Int
    /// FFmpeg media type name.
    public let mediaType: String
    /// FFmpeg codec name.
    public let codecName: String
    /// Number of demuxed packets.
    public internal(set) var packetCount = 0
    /// Frames returned by the decoder, including delayed output.
    public internal(set) var decodedFrameCount = 0
    /// Earliest presentation timestamp.
    public internal(set) var firstPTS: RationalTime?
    /// Latest presentation timestamp.
    public internal(set) var lastPTS: RationalTime?
    /// Measured presentation coverage including final packet duration.
    public internal(set) var duration: RationalTime?
    /// Complete totals by anomaly.
    public internal(set) var issueCounts: [MediaIntegrityIssueKind: Int] = [:]
}

/// One pull of the demuxer or an additional finding on the same packet.
public struct MediaIntegrityProgress: Sendable, Hashable, Codable {
    /// Cumulative packets across all streams.
    public let scannedPacketCount: Int
    /// Monotonic fraction for known lengths, ending at one.
    public let fractionCompleted: Double?
    /// New finding, if any.
    public let issue: MediaIntegrityIssue?
}

/// A complete analysis with bounded issue details and unabridged totals.
public struct MediaIntegrityReport: Sendable, Hashable, Codable {
    /// Inspected selection.
    public let source: MediaSource
    /// Requested level of inspection.
    public let scanMode: MediaIntegrityScanMode
    /// Results ordered by stream index.
    public let streamSummaries: [MediaIntegrityStreamSummary]
    /// Earliest findings in scan order up to the requested limit.
    public let issues: [MediaIntegrityIssue]
    /// All findings grouped by impact.
    public let issueCountBySeverity: [MediaIntegritySeverity: Int]
    /// All findings grouped by anomaly.
    public let issueCountByKind: [MediaIntegrityIssueKind: Int]
    /// Source and processing environment.
    public let provenance: ProcessingProvenance
    /// True if no warnings or errors were observed.
    public var isClean: Bool { issueCountBySeverity[.warning] == nil && issueCountBySeverity[.error] == nil }
}

/// Settings for a lazy integrity pass.
public struct MediaIntegrityScanRequest: Sendable, Hashable, Codable {
    /// File, DVD title or Blu-ray playlist.
    public let source: MediaSource
    /// Demux alone or demux and decode.
    public let mode: MediaIntegrityScanMode
    /// Maximum detailed findings kept by the report. Streaming always emits every finding.
    public let maxIssues: Int
    /// Minimum unexpected gap in seconds for continuous audio or video.
    public let discontinuityThreshold: Double

    /// Sets a bounded detail budget and gap tolerance. Negative limits are invalid.
    public init(source: MediaSource, mode: MediaIntegrityScanMode = .demuxOnly, maxIssues: Int = 10_000,
                discontinuityThreshold: Double = 1) {
        self.source = source
        self.mode = mode
        self.maxIssues = maxIssues
        self.discontinuityThreshold = discontinuityThreshold
    }
}

struct PacketObservation {
    let pts: RationalTime?
    let dts: RationalTime?
    let duration: Int64
    let size: Int
    let corrupt: Bool
}

struct PacketAnalyzer {
    var summary: MediaIntegrityStreamSummary
    var gapThreshold = 1.0
    var reordered = false
    private var previous: PacketObservation?
    private var end: Int64?

    init(stream: Int, type: String, codec: String) {
        summary = .init(streamIndex: stream, mediaType: type, codecName: codec)
    }

    mutating func issue(_ kind: MediaIntegrityIssueKind, _ severity: MediaIntegritySeverity,
                        _ detail: String, packet: PacketObservation? = nil,
                        expected: RationalTime? = nil, delta: Double? = nil) -> MediaIntegrityIssue {
        summary.issueCounts[kind, default: 0] += 1
        return .init(kind: kind, severity: severity, streamIndex: summary.streamIndex, mediaType: summary.mediaType,
                     packetIndex: summary.packetCount, pts: packet?.pts, dts: packet?.dts,
                     expectedTime: expected, deltaSeconds: delta, detail: detail)
    }

    mutating func observe(_ packet: PacketObservation) -> [MediaIntegrityIssue] {
        var result = [MediaIntegrityIssue]()
        if packet.corrupt { result.append(issue(.corruptPacket, .error, "Packet flagged corrupt", packet: packet)) }
        if packet.size <= 0 { result.append(issue(.emptyPacket, .warning, "Empty payload", packet: packet)) }
        if packet.pts == nil { result.append(issue(.missingPTS, .warning, "Missing presentation time", packet: packet)) }
        if packet.dts == nil { result.append(issue(.missingDTS, .warning, "Missing decode time", packet: packet)) }
        if let pts = packet.pts {
            if let last = previous?.pts, pts.rawPTS < last.rawPTS {
                result.append(issue(.nonMonotonicPTS, reordered ? .info : .warning, "Presentation time decreased",
                                    packet: packet, expected: last, delta: (pts.rawMilliseconds - last.rawMilliseconds) / 1_000))
            }
            if summary.firstPTS == nil || pts.rawPTS < (summary.firstPTS?.rawPTS ?? 0) { summary.firstPTS = pts }
            if summary.lastPTS == nil || pts.rawPTS > (summary.lastPTS?.rawPTS ?? 0) { summary.lastPTS = pts }
            let boundary = Int64(clamping: Int128(pts.rawPTS) + Int128(max(0, packet.duration)))
            end = max(end ?? boundary, boundary)
        }
        if let previous, let dts = packet.dts, let last = previous.dts, dts.rawPTS < last.rawPTS {
            result.append(issue(.nonMonotonicDTS, .error, "Decode time decreased", packet: packet,
                                expected: last, delta: (dts.rawMilliseconds - last.rawMilliseconds) / 1_000))
        } else if let previous, let current = packet.dts ?? packet.pts,
                  let prior = packet.dts == nil ? previous.pts : previous.dts,
                  summary.mediaType == "audio" || summary.mediaType == "video" {
            let ticks = Int64(clamping: Int128(prior.rawPTS) + Int128(max(0, previous.duration)))
            let expected = RationalTime(rawPTS: ticks, timebase: prior.timebase)
            let delta = (current.rawMilliseconds - expected.rawMilliseconds) / 1_000
            if delta > gapThreshold {
                result.append(issue(.timestampDiscontinuity, .warning, "Packet gap", packet: packet, expected: expected, delta: delta))
            }
        }
        previous = packet
        summary.packetCount += 1
        return result
    }

    mutating func finish(declared: RationalTime?) -> MediaIntegrityIssue? {
        guard let first = summary.firstPTS, let end else { return nil }
        let length = RationalTime(rawPTS: Int64(clamping: Int128(end) - Int128(first.rawPTS)), timebase: first.timebase)
        summary.duration = length
        guard let declared, declared.rawPTS > 0 else { return nil }
        let delta = (length.rawMilliseconds - declared.rawMilliseconds) / 1_000
        guard abs(delta) > max(0.1, declared.rawMilliseconds / 100_000) else { return nil }
        return issue(.streamDurationMismatch, .warning, "Coverage differs by more than 100 ms and 1%",
                     expected: declared, delta: delta)
    }
}

private final class IntegrityDecoder {
    private var context: UnsafeMutablePointer<AVCodecContext>?
    private var frame: UnsafeMutablePointer<AVFrame>?

    init(_ parameters: UnsafeMutablePointer<AVCodecParameters>) throws {
        guard let codec = avcodec_find_decoder(parameters.pointee.codec_id),
              let decoder = avcodec_alloc_context3(codec) else { throw EngineError.decoderFailed("No decoder") }
        context = decoder
        frame = av_frame_alloc()
        guard frame != nil else { throw EngineError.decoderFailed("Frame allocation failed") }
        try FFmpegError.check(avcodec_parameters_to_context(decoder, parameters), "copy codec parameters")
        decoder.pointee.thread_count = 1
        try FFmpegError.check(avcodec_open2(decoder, codec, nil), "open integrity decoder")
    }

    deinit {
        av_frame_free(&frame)
        avcodec_free_context(&context)
    }

    func consume(_ packet: UnsafeMutablePointer<AVPacket>?, observation: PacketObservation?,
                 analyzer: inout PacketAnalyzer) throws -> [MediaIntegrityIssue] {
        guard let context, let frame else { return [] }
        var issues = [MediaIntegrityIssue]()
        let status = avcodec_send_packet(context, packet)
        if status < 0 {
            return [analyzer.issue(.decodeError, .error, "Decoder rejected packet (\(status))", packet: observation)]
        }
        while true {
            try Task.checkCancellation()
            let code = avcodec_receive_frame(context, frame)
            if code == reel_averror_eagain() || code == reel_averror_eof() { break }
            if code < 0 {
                issues.append(analyzer.issue(.decodeError, .error, "Frame decode failed (\(code))", packet: observation))
                break
            }
            analyzer.summary.decodedFrameCount += 1
            if frame.pointee.flags & AV_FRAME_FLAG_CORRUPT != 0 || frame.pointee.decode_error_flags != 0 {
                issues.append(analyzer.issue(.corruptDecodedFrame, .error, "Decoded frame reported damage", packet: observation))
            }
            av_frame_unref(frame)
        }
        return issues
    }
}

private final class IntegrityTrack {
    var analyzer: PacketAnalyzer
    let base: Rational
    let declared: RationalTime?
    let origin: Int64
    var decoder: IntegrityDecoder?
    var openingIssue: MediaIntegrityIssue?

    init(_ stream: AVStream, parameters: UnsafeMutablePointer<AVCodecParameters>, request: MediaIntegrityScanRequest) {
        let type = parameters.pointee.codec_type
        let name = av_get_media_type_string(type).map { String(cString: $0) } ?? "unknown"
        analyzer = PacketAnalyzer(stream: Int(stream.index), type: name,
                                  codec: String(cString: avcodec_get_name(parameters.pointee.codec_id)))
        analyzer.gapThreshold = request.discontinuityThreshold
        analyzer.reordered = parameters.pointee.video_delay > 0
        base = Rational(stream.time_base.num, stream.time_base.den)
        origin = stream.start_time == reel_av_nopts() ? 0 : stream.start_time
        declared = stream.duration > 0 ? RationalTime(rawPTS: stream.duration, timebase: base) : nil
        if request.mode == .demuxAndDecode && (type == AVMEDIA_TYPE_AUDIO || type == AVMEDIA_TYPE_VIDEO) {
            do { decoder = try IntegrityDecoder(parameters) } catch {
                openingIssue = analyzer.issue(.decodeError, .error, String(describing: error))
            }
        }
    }

    func inspect(_ packet: UnsafeMutablePointer<AVPacket>) throws -> [MediaIntegrityIssue] {
        let value = packet.pointee
        func time(_ ticks: Int64) -> RationalTime? {
            ticks == reel_av_nopts() ? nil : RationalTime(rawPTS: ticks, timebase: base)
        }
        let observation = PacketObservation(pts: time(value.pts), dts: time(value.dts), duration: value.duration,
                                            size: Int(value.size), corrupt: value.flags & AV_PKT_FLAG_CORRUPT != 0)
        let decoded = value.size > 0 ? try decoder?.consume(packet, observation: observation, analyzer: &analyzer) : nil
        return analyzer.observe(observation) + (decoded ?? [])
    }

    func finish() throws -> [MediaIntegrityIssue] {
        var findings = try decoder?.consume(nil, observation: nil, analyzer: &analyzer) ?? []
        if let issue = analyzer.finish(declared: declared) { findings.append(issue) }
        decoder = nil
        return findings
    }
}

private final class IntegritySession {
    let reader: ReelEngine.MediaSource
    var packet: UnsafeMutablePointer<AVPacket>?
    var tracks: [Int: IntegrityTrack] = [:]
    var progress: Double?

    init(_ request: MediaIntegrityScanRequest, interrupt: ReadInterrupt) throws {
        guard request.maxIssues >= 0, request.discontinuityThreshold >= 0, request.discontinuityThreshold.isFinite else {
            throw TimelineError.invalidArgument
        }
        reader = try request.source.openEngineReader(interrupt: interrupt, trackLog: false)
        packet = av_packet_alloc()
        guard packet != nil else { throw EngineError.decoderFailed("Packet allocation failed") }
        for index in 0..<reader.streamCount {
            guard let stream = reader.stream(index)?.pointee, let parameters = stream.codecpar else { continue }
            let track = IntegrityTrack(stream, parameters: parameters, request: request)
            tracks[Int(stream.index)] = track
            if track.declared != nil { progress = 0 }
        }
        if (reader.formatContext?.pointee.duration ?? 0) > 0 {
            progress = 0
        }
    }

    deinit { av_packet_free(&packet) }

    func read() throws -> [MediaIntegrityIssue]? {
        guard let packet else { return nil }
        defer { av_packet_unref(packet) }
        let status = try reader.readFrame(into: packet)
        if status == reel_averror_eof() { return nil }
        try FFmpegError.check(status, "integrity demux")
        guard let track = tracks[Int(packet.pointee.stream_index)] else { return [] }
        let issues = try track.inspect(packet)
        if let pts = track.analyzer.summary.lastPTS {
            let elapsed = Double(Int128(pts.rawPTS) - Int128(track.origin)) * Double(track.base.num) / Double(track.base.den)
            let container = Double((reader.formatContext?.pointee.duration ?? 0)) / 1_000_000
            let duration = container > 0 ? container : (track.declared?.rawMilliseconds ?? 0) / 1_000
            if duration > 0 { progress = max(progress ?? 0, min(1, elapsed / duration)) }
        }
        return issues
    }
}

private actor IntegrityCursor {
    nonisolated let interrupt = ReadInterrupt()
    let request: MediaIntegrityScanRequest
    private var session: IntegritySession?
    private var pending: ArraySlice<MediaIntegrityIssue> = []
    private var count = 0
    private var done = false
    private var summaries: [MediaIntegrityStreamSummary] = []
    private var fraction: Double?

    init(_ request: MediaIntegrityScanRequest) { self.request = request }

    nonisolated func pull() async throws -> MediaIntegrityProgress? {
        try await withTaskCancellationHandler {
            try await next()
        } onCancel: { interrupt.abort() }
    }

    private func next() throws -> MediaIntegrityProgress? {
        do {
            return try autoreleasepool {
                try Task.checkCancellation()
                if done && pending.isEmpty { return nil }
                if session == nil && !done {
                    let opened = try IntegritySession(request, interrupt: interrupt)
                    session = opened
                    pending = opened.tracks.keys.sorted().compactMap { opened.tracks[$0]?.openingIssue }[...]
                }
                if pending.isEmpty, let session {
                    if let findings = try session.read() {
                        count += 1
                        pending = findings[...]
                        fraction = session.progress
                    } else {
                        for key in session.tracks.keys.sorted() {
                            try Task.checkCancellation()
                            guard let track = session.tracks[key] else { continue }
                            pending.append(contentsOf: try track.finish())
                            summaries.append(track.analyzer.summary)
                        }
                        fraction = 1
                        done = true
                        self.session = nil
                    }
                }
                try Task.checkCancellation()
                return .init(scannedPacketCount: count, fractionCompleted: fraction, issue: pending.popFirst())
            }
        } catch {
            session = nil
            try Task.checkCancellation()
            throw error
        }
    }

    func report() async throws -> MediaIntegrityReport {
        var details = [MediaIntegrityIssue]()
        var severity = [MediaIntegritySeverity: Int]()
        var kinds = [MediaIntegrityIssueKind: Int]()
        while let update = try await pull() {
            guard let issue = update.issue else { continue }
            if details.count < request.maxIssues { details.append(issue) }
            severity[issue.severity, default: 0] += 1
            kinds[issue.kind, default: 0] += 1
        }
        let operation = request.mode == .demuxOnly ? "packet integrity" : "decode integrity"
        return .init(source: request.source, scanMode: request.mode, streamSummaries: summaries, issues: details,
                     issueCountBySeverity: severity, issueCountByKind: kinds,
                     provenance: analysisProvenance(request.source, operation: operation))
    }
}

extension PsychoFrameTools {
    /// Pulls at most one packet per request. Cancellation interrupts blocked reads and releases decoder state.
    public static func streamMediaIntegrity(
        _ request: MediaIntegrityScanRequest
    ) -> AsyncThrowingStream<MediaIntegrityProgress, Error> {
        let cursor = IntegrityCursor(request)
        return AsyncThrowingStream(unfolding: { try await cursor.pull() })
    }

    /// Runs a single off-clock pass retaining only the requested number of detailed issues.
    public static func scanMediaIntegrity(_ request: MediaIntegrityScanRequest) async throws -> MediaIntegrityReport {
        try await IntegrityCursor(request).report()
    }
}
