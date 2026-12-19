import CReelDeps
import Foundation
import ReelEngine

/// Source of the 16-color DVD subpicture palette.
public enum DVDCLUTProvenance: Sendable, Hashable {
    /// Program-chain colors supplied by the DVD title demuxer.
    case ifoPalette
    /// Palette carried by the selected container stream.
    case containerMetadata
    /// No valid CLUT was present and the decoder supplied colors.
    case defaultFallback
}

/// Failures specific to native bitmap subtitle extraction.
public enum BitmapSubtitleError: Error, Sendable, Equatable {
    /// No matching PGS or DVD subpicture stream was found.
    case trackNotFound
    /// Invalid geometry, pixel storage or display commands.
    case invalidBitmap
    /// A declared canvas or bitmap exceeds 3840 by 2160 pixels.
    case allocationLimitExceeded
    /// Collecting another cue would exceed the request's count or RGBA budget.
    case collectionLimitExceeded
}

/// A single off-clock bitmap track and limits for in-memory collection.
public struct BitmapSubtitleExtractionRequest: Sendable {
    /// File, DVD title or Blu-ray playlist to inspect.
    public let source: MediaSource
    /// Absolute demuxer stream index, or nil to choose the first supported track.
    public let streamIndex: Int?
    /// Maximum cue count for the collecting API.
    public let maximumCues: Int
    /// Maximum retained RGBA payload in bytes for the collecting API.
    public let maximumBytes: Int

    /// Selects a track and collection limits. Streaming retains only the active display and lookahead.
    public init(source: MediaSource, streamIndex: Int? = nil, maximumCues: Int = 10_000, maximumBytes: Int = 256 * 1_024 * 1_024) {
        self.source = source
        self.streamIndex = streamIndex
        self.maximumCues = maximumCues
        self.maximumBytes = maximumBytes
    }
}

/// One owned bitmap in display composition order.
public struct BitmapSubtitleObject: Sendable {
    /// PGS forced composition flag or DVD forced-display command.
    public let isForced: Bool
    /// Top-left placement and dimensions in canvas pixels.
    public let placementRect: CGRect
    /// Number of bytes between adjacent top-down rows.
    public let bytesPerRow: Int
    /// Owned, tightly packed premultiplied RGBA8 pixels in the playback decoder's sRGB space.
    public let rgba: Data
}

/// A visible display set, closed by a stop command, replacement or clear display.
public struct BitmapSubtitleCue: Sendable {
    /// Inclusive presentation time in the source clock.
    public let startTime: RationalTime
    /// Exclusive stop time, or nil when the stream ends with no known stop.
    public internal(set) var endTime: RationalTime?
    /// Native pixel coordinate space for all objects.
    public let canvasSize: VideoSize
    /// Bitmap objects in composition order.
    public let objects: [BitmapSubtitleObject]
    /// Whether at least one object requests forced display.
    public var hasForcedObjects: Bool { objects.contains(where: \.isForced) }
    /// Whether every visible object requests forced display.
    public var isFullyForced: Bool { !objects.isEmpty && objects.allSatisfy(\.isForced) }
    /// Origin of DVD colors, nil for PGS.
    public let dvdCLUTProvenance: DVDCLUTProvenance?
    /// Sixteen 0xRRGGBBAA entries before SPU contrast commands, when available.
    public let dvdPaletteRGBA: [UInt32]?
}

/// A bounded collection of visible cues from a single bitmap track.
public struct BitmapSubtitleExtractionResult: Sendable {
    /// Cues in display order. Empty clear events close the preceding cue.
    public let cues: [BitmapSubtitleCue]
    /// Number of visible display sets.
    public var cueCount: Int { cues.count }
    /// Total number of decoded objects.
    public var objectCount: Int { cues.reduce(0) { $0 + $1.objects.count } }
    /// Number of cues containing at least one forced object.
    public var forcedCueCount: Int { cues.count(where: \.hasForcedObjects) }
    /// Number of forced objects across all cues.
    public var forcedObjectCount: Int { cues.reduce(0) { $0 + $1.objects.count(where: \.isForced) } }
    /// Origin of DVD palette data, nil for PGS.
    public let dvdCLUTProvenance: DVDCLUTProvenance?
    /// Sixteen 0xRRGGBBAA entries if a DVD CLUT was available.
    public let dvdPaletteRGBA: [UInt32]?
    /// Track identity, decoder, pixel storage and palette fallbacks.
    public let provenance: ProcessingProvenance
}

extension PsychoFrameTools {
    /// Pulls one visible PGS or DVD SPU cue at a time. Cancelling iteration interrupts demux I/O.
    public static func extractBitmapSubtitles(
        _ request: BitmapSubtitleExtractionRequest
    ) -> AsyncThrowingStream<BitmapSubtitleCue, Error> {
        BitmapCursor(request).stream()
    }

    /// Collects a track up to both request limits, throwing instead of silently truncating cues.
    @concurrent
    public static func extractAllBitmapSubtitles(
        _ request: BitmapSubtitleExtractionRequest
    ) async throws -> BitmapSubtitleExtractionResult {
        let cursor = BitmapCursor(request)
        var cues: [BitmapSubtitleCue] = []
        var remaining = request.maximumBytes
        for try await cue in cursor.stream() {
            try Task.checkCancellation()
            guard cues.count < request.maximumCues else { throw BitmapSubtitleError.collectionLimitExceeded }
            for object in cue.objects {
                guard object.rgba.count <= remaining else { throw BitmapSubtitleError.collectionLimitExceeded }
                remaining -= object.rgba.count
            }
            cues.append(cue)
        }
        try Task.checkCancellation()
        return try await cursor.result(cues)
    }
}

private actor BitmapCursor {
    let request: BitmapSubtitleExtractionRequest
    nonisolated let interrupt = ReadInterrupt()
    private var track: BitmapTrack?
    private var pending: BitmapSubtitleCue?

    init(_ request: BitmapSubtitleExtractionRequest) { self.request = request }

    nonisolated func stream() -> AsyncThrowingStream<BitmapSubtitleCue, Error> {
        AsyncThrowingStream(unfolding: {
            try Task.checkCancellation()
            let job = Task(priority: .background) { try await self.next() }
            return try await withTaskCancellationHandler {
                try await job.value
            } onCancel: {
                job.cancel()
                self.interrupt.abort()
            }
        })
    }

    func next() throws -> BitmapSubtitleCue? {
        do {
            try Task.checkCancellation()
            if track == nil { track = try BitmapTrack(request, interrupt: interrupt) }
            guard let track else { return nil }
            while let display = try autoreleasepool(invoking: { try track.nextDisplay() }) {
                try Task.checkCancellation()
                let previous = pending
                pending = display.objects.isEmpty ? nil : display
                if var cue = previous {
                    if cue.endTime == nil || cue.endTime.map({ display.startTime < $0 }) == true {
                        cue.endTime = display.startTime
                    }
                    if cue.endTime.map({ $0 > cue.startTime }) == true { return cue }
                }
            }
            try Task.checkCancellation()
            defer { pending = nil }
            return pending
        } catch {
            track = nil
            pending = nil
            try Task.checkCancellation()
            throw error
        }
    }

    func result(_ cues: [BitmapSubtitleCue]) throws -> BitmapSubtitleExtractionResult {
        guard let track else { throw BitmapSubtitleError.trackNotFound }
        let palette = track.palette
        return .init(
            cues: cues, dvdCLUTProvenance: palette?.provenance, dvdPaletteRGBA: palette?.rgba,
            provenance: .offClock(
                source: String(describing: request.source), index: track.decoder.streamIndex, time: cues.first?.startTime,
                input: track.decoder.codecName, output: "premultiplied RGBA8", renderer: "libavcodec", depth: 8,
                fallbacks: palette?.provenance == .defaultFallback ? ["DVD default palette"] : []
            )
        )
    }
}

/// Owned exclusively by BitmapCursor. PGS continuation packets inherit the PCS timestamp.
private final class BitmapTrack {
    let reader: ReelEngine.MediaSource
    let decoder: ReelEngine.SubtitleDecoder
    let palette: DVDPalette?
    let videoCanvas: VideoSize?
    private var assembler = BDMVPlaylistExporter.PGSAssembler()
    private var sets: ArraySlice<BDMVPlaylistExporter.PGSAssembler.DisplaySet> = []

    init(_ request: BitmapSubtitleExtractionRequest, interrupt: ReadInterrupt) throws {
        let reader = try request.source.openEngineReader(interrupt: interrupt, trackLog: false)
        self.reader = reader
        let index = (0..<reader.streamCount).first { index in
            guard request.streamIndex == nil || request.streamIndex == index,
                  let codec = reader.stream(index)?.pointee.codecpar.pointee.codec_id else { return false }
            return codec == AV_CODEC_ID_HDMV_PGS_SUBTITLE || codec == AV_CODEC_ID_DVD_SUBTITLE
        }
        guard let index, let stream = reader.stream(index)?.pointee, let parameters = stream.codecpar else {
            throw BitmapSubtitleError.trackNotFound
        }
        let params = parameters.pointee
        if params.width > 0 || params.height > 0 {
            try BitmapDisplayMetadata.validate(Int(params.width), Int(params.height))
        }
        if params.codec_id == AV_CODEC_ID_DVD_SUBTITLE {
            let data = params.extradata.map { Data(bytes: $0, count: max(0, Int(params.extradata_size))) } ?? Data()
            palette = DVDPalette.parse(data, fromIFO: request.source.isDVDTitle)
        } else {
            palette = nil
        }
        let video = reader.videoStreamIndex.flatMap { reader.stream($0)?.pointee.codecpar.pointee }
        videoCanvas = video.map { VideoSize(width: Int($0.width), height: Int($0.height)) }
        decoder = try ReelEngine.SubtitleDecoder(
            parameters: parameters, streamIndex: index, timeBase: Rational(stream.time_base.num, stream.time_base.den)
        )
        if let size = decoder.canvasSize { try BitmapDisplayMetadata.validate(size.width, size.height) }
    }

    func nextDisplay() throws -> BitmapSubtitleCue? {
        while true {
            try Task.checkCancellation()
            if let set = sets.popFirst() {
                return try decoder.extractDisplay(set.bytes, pts: set.pts, dvd: false, videoCanvas: videoCanvas, palette: nil)
            }
            guard let packet = try reader.readPacket() else { return nil }
            guard packet.streamIndex == decoder.streamIndex else { continue }
            let pts = packet.rawPTS ?? packet.rawDTS
            if let palette {
                guard let pts else { continue }
                if let cue = try decoder.extractDisplay(
                    Array(packet.data), pts: pts, dvd: true, videoCanvas: videoCanvas, palette: palette
                ) { return cue }
            } else {
                sets = try assembler.append(
                    Array(packet.data), pts: pts, dts: packet.rawDTS ?? pts ?? 0, position: packet.position ?? -1
                )[...]
            }
        }
    }
}
