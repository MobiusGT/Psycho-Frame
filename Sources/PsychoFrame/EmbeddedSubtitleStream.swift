import Foundation
import ReelCore
import ReelEngine

/// Bounded, spec-compliant DVD Sub-Picture Unit (SPU) packet reassembler.
///
/// DVD-Video MPEG-PS streams split multi-kilobyte SPUs across ~2048-byte PES packets, whereas
/// Matroska VobSub blocks store one complete SPU per packet. Reassembling and validating SPUs
/// before `avcodec_decode_subtitle2` prevents orphaned post-seek fragments or truncated payloads
/// from poisoning `dvdsubdec`'s internal buffer and logging `[dvdsub] Invalid command offset`.
struct DVDSubpictureReassembler: Sendable {
    /// DVD-Video limits an SPU to 53,220 bytes (uint16 max 65,535); HD-DVD allows 32-bit lengths.
    static let maxStandardSPUSize = 65_535
    static let maxExtendedSPUSize = 1 << 20
    static let maxTrailingPadding = 16

    struct Header: Sendable, Equatable {
        let spuSize: Int
        let commandOffset: Int
        let offsetSize: Int
        let headerSize: Int
    }

    private struct Pending {
        var buffer: Data
        let header: Header
        let pts: Int64?
        let duration: Int64
    }

    private var pending: Pending?

    var hasPartialBuffer: Bool { pending != nil }

    mutating func reset() {
        pending = nil
    }

    /// Consumes one incoming VobSub PES/block payload and returns zero or more complete,
    /// command-table-validated SPU packets preserving the starting packet's PTS and duration.
    mutating func push(_ packet: SubtitleSourcePacket) -> [SubtitleSourcePacket] {
        guard !packet.data.isEmpty else { return [] }

        if var active = pending {
            // A distinct non-nil PTS signals a new SPU (the prior SPU was truncated or interrupted).
            if let incomingPTS = packet.pts, let activePTS = active.pts, incomingPTS != activePTS {
                pending = nil
                return startFresh(with: packet)
            }
            let remaining = active.header.spuSize - active.buffer.count
            if packet.data.count > remaining + Self.maxTrailingPadding {
                // Incoming payload overflows the expected SPU boundary; drop the stalled partial
                // buffer and attempt to resync on this packet as a new SPU header.
                pending = nil
                return startFresh(with: packet)
            }
            active.buffer.append(packet.data)
            if active.buffer.count >= active.header.spuSize {
                pending = nil
                return finalize(
                    data: active.buffer,
                    header: active.header,
                    pts: active.pts,
                    duration: active.duration
                )
            }
            pending = active
            return []
        }

        return startFresh(with: packet)
    }

    private mutating func startFresh(with packet: SubtitleSourcePacket) -> [SubtitleSourcePacket] {
        // An un-timestamped packet while idle is an orphaned continuation fragment (e.g. post-seek).
        guard packet.pts != nil else { return [] }
        guard let header = Self.parseHeader(packet.data) else { return [] }

        if packet.data.count >= header.spuSize {
            return finalize(
                data: packet.data,
                header: header,
                pts: packet.pts,
                duration: packet.duration
            )
        }

        var buffer = Data()
        buffer.reserveCapacity(header.spuSize)
        buffer.append(packet.data)
        pending = Pending(buffer: buffer, header: header, pts: packet.pts, duration: packet.duration)
        return []
    }

    private func finalize(
        data: Data,
        header: Header,
        pts: Int64?,
        duration: Int64
    ) -> [SubtitleSourcePacket] {
        let payload = data.count == header.spuSize ? data : Data(data.prefix(header.spuSize))
        guard Self.hasValidCommandChain(payload, header: header) else { return [] }
        return [SubtitleSourcePacket(data: payload, pts: pts, duration: duration)]
    }

    /// Parses standard 16-bit DVD SPU headers (`spuSize` at `0..1`, `cmdOffset` at `2..3`) and
    /// extended 32-bit HD-DVD headers (`0x0000`, `spuSize` at `2..5`, `cmdOffset` at `6..9`).
    static func parseHeader(_ data: Data) -> Header? {
        guard data.count >= 4 else { return nil }
        let rawSize = readBE16(data, at: 0)
        if rawSize == 0 {
            guard data.count >= 10 else { return nil }
            let extSize = readBE32(data, at: 2)
            let extCmd = readBE32(data, at: 6)
            guard extSize >= 14,
                  extSize <= maxExtendedSPUSize,
                  extCmd >= 10,
                  extCmd + 6 <= extSize else {
                return nil
            }
            return Header(spuSize: extSize, commandOffset: extCmd, offsetSize: 4, headerSize: 10)
        }
        let spuSize = rawSize
        let cmdOffset = readBE16(data, at: 2)
        guard spuSize >= 10,
              spuSize <= maxStandardSPUSize,
              cmdOffset >= 4,
              cmdOffset + 4 <= spuSize else {
            return nil
        }
        return Header(spuSize: spuSize, commandOffset: cmdOffset, offsetSize: 2, headerSize: 4)
    }

    /// Validates that the Display Control Sequence Table (DCSQT) chain is monotonic (`next >= cur`)
    /// so `dvdsubdec` never hits `[dvdsub] Invalid command offset`.
    static func hasValidCommandChain(_ data: Data, header: Header) -> Bool {
        let count = data.count
        let minBlock = 2 + header.offsetSize
        var cmdPos = header.commandOffset
        guard cmdPos >= header.headerSize, cmdPos + minBlock <= count else { return false }

        for _ in 0..<64 {
            let nextPos = header.offsetSize == 4
                ? readBE32(data, at: cmdPos + 2)
                : readBE16(data, at: cmdPos + 2)
            if nextPos < cmdPos {
                return false
            }
            if nextPos == cmdPos || nextPos + minBlock > count {
                return true
            }
            cmdPos = nextPos
        }
        return false
    }

    /// Inspects a valid complete SPU that decoded to no visible bitmap and returns the relative
    /// stop-display delay in milliseconds if the DCSQ explicitly requests clearing the screen
    /// (`STP_DSP` / `0x02` without `STA_DSP` / `0x01`, or all-zero contrast `0x04 00 00`).
    static func explicitClearDelayMs(in data: Data) -> Int64? {
        guard let header = parseHeader(data), hasValidCommandChain(data, header: header) else { return nil }
        let count = data.count
        let minBlock = 2 + header.offsetSize
        var cmdPos = header.commandOffset
        var hasStart = false
        var hasBitmapOffset = false
        var stopDelayMs: Int64?
        var zeroAlphaDelayMs: Int64?

        for _ in 0..<64 {
            guard cmdPos >= header.headerSize, cmdPos + minBlock <= count else { break }
            let date = Int64(readBE16(data, at: cmdPos))
            let delayMs = (date << 10) / 90
            let nextPos = header.offsetSize == 4
                ? readBE32(data, at: cmdPos + 2)
                : readBE16(data, at: cmdPos + 2)
            var pos = cmdPos + minBlock
            while pos < count {
                let cmd = data[data.index(data.startIndex, offsetBy: pos)]
                pos += 1
                switch cmd {
                case 0x00, 0x01:
                    hasStart = true
                case 0x02:
                    stopDelayMs = stopDelayMs ?? delayMs
                case 0x03:
                    pos += 2
                case 0x04:
                    guard pos + 2 <= count else { return nil }
                    let a0 = data[data.index(data.startIndex, offsetBy: pos)]
                    let a1 = data[data.index(data.startIndex, offsetBy: pos + 1)]
                    if a0 == 0, a1 == 0 { zeroAlphaDelayMs = zeroAlphaDelayMs ?? delayMs }
                    pos += 2
                case 0x05, 0x85:
                    pos += 6
                case 0x06:
                    hasBitmapOffset = true
                    pos += 4
                case 0x86:
                    hasBitmapOffset = true
                    pos += 8
                case 0x83:
                    pos += 768
                case 0x84:
                    pos += 256
                case 0xFF:
                    pos = count
                default:
                    pos = count
                }
            }
            if nextPos <= cmdPos || nextPos + minBlock > count { break }
            cmdPos = nextPos
        }

        if let stopDelayMs, !hasStart || !hasBitmapOffset {
            return stopDelayMs
        }
        if let zeroAlphaDelayMs, hasBitmapOffset {
            return zeroAlphaDelayMs
        }
        return nil
    }

    private static func readBE16(_ data: Data, at offset: Int) -> Int {
        let base = data.index(data.startIndex, offsetBy: offset)
        let hi = Int(data[base])
        let lo = Int(data[data.index(after: base)])
        return (hi << 8) | lo
    }

    private static func readBE32(_ data: Data, at offset: Int) -> Int {
        let i0 = data.index(data.startIndex, offsetBy: offset)
        let i1 = data.index(after: i0)
        let i2 = data.index(after: i1)
        let i3 = data.index(after: i2)
        return (Int(data[i0]) << 24) | (Int(data[i1]) << 16) | (Int(data[i2]) << 8) | Int(data[i3])
    }
}

struct EmbeddedSubtitleTrack: Sendable {
    let store: PacketStore
    let parameters: CodecParameters
    let format: SubtitleFormat
    let matroska: Bool
    let title: String?
    let language: String?
    let origin: MediaTime
    let source: MediaSource
    let cssPath: URL?
    let fallbackCanvasWidth: Int
    let fallbackCanvasHeight: Int

    init(
        store: PacketStore,
        parameters: CodecParameters,
        format: SubtitleFormat,
        matroska: Bool,
        title: String?,
        language: String?,
        origin: MediaTime,
        source: MediaSource,
        cssPath: URL?,
        fallbackCanvasWidth: Int = 0,
        fallbackCanvasHeight: Int = 0
    ) {
        self.store = store
        self.parameters = parameters
        self.format = format
        self.matroska = matroska
        self.title = title
        self.language = language
        self.origin = origin
        self.source = source
        self.cssPath = cssPath
        self.fallbackCanvasWidth = fallbackCanvasWidth
        self.fallbackCanvasHeight = fallbackCanvasHeight
    }

    func decoder() throws -> SubtitleDecoder {
        try SubtitleDecoder(parameters: parameters, fileName: source.displayFileName, title: title, language: language)
    }

    static let lookBehind = MediaTime.seconds(8)
    static let lookAhead = MediaTime.milliseconds(500)
    static let minLookBehindBytes: Int64 = 16 * 1024 * 1024
    static let maxLocalLookBehindBytes: Int64 = 96 * 1024 * 1024
    static let maxNetworkLookBehindBytes: Int64 = 64 * 1024 * 1024
    static let lookBehindSafetyMultiplier: Double = 1.25
    static let maxLookBehindPackets = 65_536

    /// Computes a deterministic cold-seek subtitle look-behind byte budget scaled to the media
    /// bitrate (`effectiveBytesPerSecond * lookBehindSeconds * safetyMultiplier`), clamped between
    /// 16 MiB and 96 MiB (local) or 64 MiB (mounted network/SMB share).
    static func lookBehindByteBudget(
        containerBitRateBitsPerSecond: Int64?,
        fileSizeBytes: Int64?,
        durationSeconds: Double?,
        lookBehindSeconds: Double = lookBehind.seconds + lookAhead.seconds,
        safetyMultiplier: Double = lookBehindSafetyMultiplier,
        isNetworkShare: Bool = false
    ) -> Int64 {
        let ceiling = isNetworkShare ? maxNetworkLookBehindBytes : maxLocalLookBehindBytes
        guard lookBehindSeconds.isFinite, lookBehindSeconds > 0,
              safetyMultiplier.isFinite, safetyMultiplier > 0 else {
            return minLookBehindBytes
        }
        let effectiveBytesPerSecond: Double?
        if let bitRate = containerBitRateBitsPerSecond, bitRate > 0 {
            effectiveBytesPerSecond = Double(bitRate) / 8.0
        } else if let fileSize = fileSizeBytes, fileSize > 0,
                  let duration = durationSeconds, duration.isFinite, duration > 0 {
            effectiveBytesPerSecond = Double(fileSize) / duration
        } else {
            effectiveBytesPerSecond = nil
        }
        guard let effectiveBytesPerSecond, effectiveBytesPerSecond > 0, !effectiveBytesPerSecond.isNaN else {
            return minLookBehindBytes
        }
        let target = effectiveBytesPerSecond * lookBehindSeconds * safetyMultiplier
        if target.isNaN { return minLookBehindBytes }
        if target >= Double(ceiling) { return ceiling }
        if target <= Double(minLookBehindBytes) { return minLookBehindBytes }
        return Int64(target.rounded(.up))
    }

    static func lookBehindByteBudget(
        for reader: ReelEngine.MediaSource,
        lookBehindSeconds: Double = lookBehind.seconds + lookAhead.seconds
    ) -> Int64 {
        lookBehindByteBudget(
            containerBitRateBitsPerSecond: reader.bitRate.map(Int64.init),
            fileSizeBytes: reader.fileSize,
            durationSeconds: effectiveDurationSeconds(of: reader),
            lookBehindSeconds: lookBehindSeconds,
            isNetworkShare: reader.mountedShare
        )
    }

    private static func effectiveDurationSeconds(of reader: ReelEngine.MediaSource) -> Double? {
        guard var duration = reader.duration, duration > .zero else { return nil }
        if reader.formatName.contains("matroska"),
           let start = reader.startTime, start > .zero, start < duration {
            duration -= start
        }
        let seconds = duration.seconds
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    /// Keep A/V streams enabled so an absent or very sparse subtitle cannot
    /// make one av_read_frame skip directly to EOF. Bound malformed timestamps too.
    static func window(
        in reader: ReelEngine.MediaSource,
        stream: Int,
        at target: MediaTime,
        origin: MediaTime,
        byteBudget: Int64? = nil
    ) throws -> [Packet] {
        let start = max(origin, target - lookBehind)
        try reader.seek(toKeyframe: start)
        let limit = target + lookAhead
        let budget = byteBudget ?? lookBehindByteBudget(for: reader)
        let stopStream = reader.videoStreamIndex ?? reader.audioStreamIndex
        var packets: [Packet] = []
        let initialBytes = reader.bytesRead
        for _ in 0..<maxLookBehindPackets {
            try Task.checkCancellation()
            guard reader.bytesRead - initialBytes < budget, let packet = try reader.readPacket() else { break }
            if let stopStream, packet.streamIndex == stopStream, let time = packet.time, time > limit { break }
            if packet.streamIndex == stream { packets.append(packet) }
        }
        return packets
    }

    /// Keeps packets occurring before `cutoff` while preserving un-timestamped continuation PES
    /// fragments belonging to an SPU whose starting packet preceded `cutoff`.
    static func prefixPackets(_ packets: [Packet], before cutoff: MediaTime) -> [Packet] {
        var result: [Packet] = []
        result.reserveCapacity(packets.count)
        var keepContinuations = false
        for packet in packets {
            if let time = packet.time {
                keepContinuations = time < cutoff
                if keepContinuations { result.append(packet) }
            } else if keepContinuations {
                result.append(packet)
            }
        }
        return result
    }
}

/// Confined to the subtitle actor. A cursor follows the existing demuxer's
/// packet store. Each discontinuity starts with fresh codec and palette state.
final class EmbeddedSubtitleStream {
    let track: EmbeddedSubtitleTrack
    private var cursor: PacketStore.Cursor
    private var decoder: SubtitleDecoder
    private var dvdReassembler = DVDSubpictureReassembler()
    private var events: [SubtitleTextEvent] = []
    private var orders: [Int?] = []
    private(set) var timeline = BitmapSubtitleTimeline()
    private var dirty = true
    private var lastReset: MediaTime
    private(set) var backfilledEpoch: UInt64?

    init(_ track: EmbeddedSubtitleTrack) throws {
        self.track = track
        lastReset = track.store.playhead
        decoder = try track.decoder()
        cursor = track.store.audioCursor(streamIndex: track.parameters.streamIndex, at: .init(microseconds: .min))
    }

    func reset(with prefix: [Packet]? = nil) throws {
        lastReset = track.store.playhead
        decoder = try track.decoder()
        dvdReassembler.reset()
        cursor = track.store.audioCursor(streamIndex: track.parameters.streamIndex, at: .init(microseconds: .min))
        events.removeAll()
        orders.removeAll()
        timeline = BitmapSubtitleTimeline()
        dirty = true
        backfilledEpoch = prefix == nil ? nil : cursor.epoch
        if let prefix {
            for packet in prefix { consume(packet) }
            // Flush any incomplete SPU at the backfill boundary before reading live store packets.
            dvdReassembler.reset()
            decoder.flush()
        }
    }

    func consume(_ packet: Packet) {
        if decoder.isBitmap {
            let source = SubtitleSourcePacket(packet)
            if track.format == .vobsub {
                consumeVobSub(source)
            } else {
                decodeAndInsertBitmap(source)
            }
            return
        }
        // Matroska ASS BlockDuration is authoritative, even for zero-length events.
        if track.matroska, track.format == .ass, packet.rawDuration <= 0 { return }
        let source = SubtitleSourcePacket(packet)
        guard let update = try? decoder.decodeText(source) else { return }
        switch update {
        case .added(let added):
            let order = track.format == .ass ? ContainerSubtitleLoader.parseMatroskaASSReadOrder(from: source.data) : nil
            events.append(contentsOf: added)
            orders.append(contentsOf: repeatElement(order, count: added.count))
        case .replaced(let replaced, _):
            events = replaced
            orders = Array(repeating: nil, count: replaced.count)
        }
        dirty = true
    }

    func consumeVobSub(_ source: SubtitleSourcePacket) {
        for assembled in dvdReassembler.push(source) {
            if !decodeAndInsertBitmap(assembled),
               let rawPTS = assembled.pts,
               let clearDelayMs = DVDSubpictureReassembler.explicitClearDelayMs(in: assembled.data) {
                let rawStart = MediaTime(
                    value: rawPTS,
                    timeBaseNum: decoder.timeBase.num,
                    timeBaseDen: decoder.timeBase.den
                ) + .milliseconds(clearDelayMs)
                var clearSet = BitmapDisplaySet(
                    start: rawStart,
                    end: nil,
                    rects: [],
                    canvasWidth: resolvedCanvasWidth(for: []),
                    canvasHeight: resolvedCanvasHeight(for: [])
                )
                if applyOriginShift(&clearSet) {
                    timeline.insert(clearSet)
                }
            }
        }
    }

    @discardableResult
    private func decodeAndInsertBitmap(_ source: SubtitleSourcePacket) -> Bool {
        let decoded: BitmapDisplaySet?
        do {
            decoded = try decoder.decodeBitmap(source)
        } catch {
            if track.format == .vobsub { decoder.flush() }
            return false
        }
        guard var set = decoded else {
            if track.format == .vobsub { decoder.flush() }
            return false
        }
        if set.canvasWidth <= 0 || set.canvasHeight <= 0 {
            set.canvasWidth = resolvedCanvasWidth(for: set.rects)
            set.canvasHeight = resolvedCanvasHeight(for: set.rects)
        }
        guard applyOriginShift(&set) else { return true }
        timeline.insert(set)
        return true
    }

    private func applyOriginShift(_ set: inout BitmapDisplaySet) -> Bool {
        guard track.origin > .zero else { return true }
        if let end = set.end {
            let shiftedEnd = end - track.origin
            guard shiftedEnd > .zero else { return false }
            set.end = shiftedEnd
        }
        set.start = max(.zero, set.start - track.origin)
        return true
    }

    private func resolvedCanvasWidth(for rects: [BitmapSubtitleRect]) -> Int {
        if track.fallbackCanvasWidth > 0 { return track.fallbackCanvasWidth }
        guard track.format == .vobsub else { return 0 }
        let maxX = rects.map { $0.rect.x + $0.rect.width }.max() ?? 0
        return max(720, maxX)
    }

    private func resolvedCanvasHeight(for rects: [BitmapSubtitleRect]) -> Int {
        if track.fallbackCanvasHeight > 0 { return track.fallbackCanvasHeight }
        guard track.format == .vobsub else { return 0 }
        let maxY = rects.map { $0.rect.y + $0.rect.height }.max() ?? 0
        return maxY > 480 ? 576 : 480
    }

    func textSpec() -> EmbeddedTextTrackSpec? {
        guard !decoder.isBitmap else { return nil }
        let normalized = ContainerSubtitleLoader.normalizeEmbeddedTextEvents(events, readOrders: orders, shiftOrigin: track.origin)
        return EmbeddedTextTrackSpec(header: decoder.header, format: track.format, events: normalized)
    }

    /// Return a new ASS snapshot only when the set of cues changed.
    func readAvailable() throws -> EmbeddedTextTrackSpec? {
        // SubtitleDecoder retains text packets for charset fallback. Periodically
        // rebuild from the store's sliding window so history stays bounded.
        if !decoder.isBitmap, track.store.playhead - lastReset > track.store.limits.behind + .seconds(30) {
            try reset()
        }
        while !Task.isCancelled {
            switch track.store.next(&cursor) {
            case .packet(let packet):
                consume(packet)
            case .invalidated:
                try reset()
            case .needMore, .endOfStream:
                if decoder.isBitmap {
                    timeline.prune(before: track.store.playhead - track.store.limits.behind - track.origin)
                    return nil
                }
                guard dirty else { return nil }
                dirty = false
                return textSpec()
            }
        }
        return nil
    }
}
