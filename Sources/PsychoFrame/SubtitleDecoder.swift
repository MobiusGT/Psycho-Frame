import CReelDeps
import Foundation
import ReelEngine

/// Metadata read before the playback decoder expands an indexed bitmap.
struct BitmapDisplayMetadata {
    var canvas: VideoSize?
    var forced: [Bool] = []
    var startOffset: Int64 = 0
    var stopOffset: Int64?

    static func validate(_ width: Int, _ height: Int) throws {
        guard width <= 3_840, height <= 2_160 else { throw BitmapSubtitleError.allocationLimitExceeded }
        guard width > 0, height > 0 else { throw BitmapSubtitleError.invalidBitmap }
    }

    static func pgs(_ bytes: [UInt8]) throws -> Self {
        var metadata = Self()
        var offset = 0
        while offset < bytes.count {
            guard offset + 3 <= bytes.count else { throw BitmapSubtitleError.invalidBitmap }
            let type = bytes[offset]
            let payload = offset + 3
            let end = payload + bytes.word(offset + 1)
            guard end <= bytes.count else { throw BitmapSubtitleError.invalidBitmap }
            if type == 0x16 {
                guard payload + 11 <= end else { throw BitmapSubtitleError.invalidBitmap }
                let width = bytes.word(payload)
                let height = bytes.word(payload + 2)
                try validate(width, height)
                metadata.canvas = VideoSize(width: width, height: height)
                var object = payload + 11
                for _ in 0..<bytes[payload + 10] {
                    guard object + 8 <= end else { throw BitmapSubtitleError.invalidBitmap }
                    let flags = bytes[object + 3]
                    metadata.forced.append(flags & 0x40 != 0)
                    object += flags & 0x80 == 0 ? 8 : 16
                    guard object <= end else { throw BitmapSubtitleError.invalidBitmap }
                }
            } else if type == 0x15 {
                guard payload + 4 <= end else { throw BitmapSubtitleError.invalidBitmap }
                if bytes[payload + 3] & 0x80 != 0 {
                    guard payload + 11 <= end else { throw BitmapSubtitleError.invalidBitmap }
                    try validate(bytes.word(payload + 7), bytes.word(payload + 9))
                }
            }
            offset = end
        }
        return metadata
    }

    /// DVD control sequence dates are multiples of 1024 ticks on the 90 kHz clock.
    static func dvd(_ bytes: [UInt8]) throws -> Self {
        guard bytes.count >= 4 else { throw BitmapSubtitleError.invalidBitmap }
        var metadata = Self()
        let limit = bytes.word(0)
        var sequence = bytes.word(2)
        guard limit <= bytes.count, sequence >= 4 else { throw BitmapSubtitleError.invalidBitmap }
        while true {
            guard sequence + 4 <= limit else { throw BitmapSubtitleError.invalidBitmap }
            let date = Int64(bytes.word(sequence)) * 1_024
            let next = bytes.word(sequence + 2)
            let end = next == sequence ? limit : next
            guard end <= limit, end > sequence + 4 else { throw BitmapSubtitleError.invalidBitmap }
            var cursor = sequence + 4
            while cursor < end, bytes[cursor] != 0xff {
                let command = bytes[cursor]
                cursor += 1
                switch command {
                case 0, 1:
                    metadata.forced = [command == 0]
                    metadata.startOffset = date
                case 2:
                    metadata.stopOffset = date
                case 3, 4:
                    cursor += 2
                case 5:
                    guard cursor + 6 <= end else { throw BitmapSubtitleError.invalidBitmap }
                    func length(_ start: Int) -> Int {
                        let first = bytes.word(start) >> 4
                        let last = bytes.word(start + 1) & 0xfff
                        return last - first + 1
                    }
                    try validate(length(cursor), length(cursor + 3))
                    cursor += 6
                case 6:
                    cursor += 4
                case 7:
                    guard cursor + 2 <= end, bytes.word(cursor) >= 2 else { throw BitmapSubtitleError.invalidBitmap }
                    cursor += bytes.word(cursor)
                default:
                    throw BitmapSubtitleError.invalidBitmap
                }
            }
            guard cursor < end else { throw BitmapSubtitleError.invalidBitmap }
            if next == sequence { return metadata }
            sequence = next
        }
    }
}

private extension Array where Element == UInt8 {
    func word(_ offset: Int) -> Int { Int(self[offset]) << 8 | Int(self[offset + 1]) }
}

struct DVDPalette {
    let provenance: DVDCLUTProvenance
    let rgba: [UInt32]?

    static func parse(_ data: Data, fromIFO: Bool) -> Self {
        let origin: DVDCLUTProvenance = fromIFO ? .ifoPalette : .containerMetadata
        let text = String(decoding: data, as: UTF8.self)
        if let line = text.split(whereSeparator: \.isNewline).first(where: { $0.lowercased().hasPrefix("palette:") }) {
            let entries = line.dropFirst(8).split(separator: ",").compactMap { value -> UInt32? in
                let hex = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard hex.count == 6, let rgb = UInt32(hex, radix: 16) else { return nil }
                return rgb << 8 | 255
            }
            if entries.count == 16 { return Self(provenance: origin, rgba: entries) }
        } else if data.count == 64 {
            // DVD program-chain CLUT entries are stored as 0, Y, Cr, Cb.
            let bytes = Array(data)
            let entries = stride(from: 0, to: 64, by: 4).map { offset -> UInt32 in
                let y = 298 * (Int(bytes[offset + 1]) - 16)
                let cr = Int(bytes[offset + 2]) - 128
                let cb = Int(bytes[offset + 3]) - 128
                func channel(_ value: Int) -> UInt32 { UInt32(UInt8(clamping: (value + 128) >> 8)) }
                let red = channel(y + 409 * cr)
                let green = channel(y - 100 * cb - 208 * cr)
                let blue = channel(y + 516 * cb)
                return red << 24 | green << 16 | blue << 8 | 255
            }
            return Self(provenance: origin, rgba: entries)
        }
        return Self(provenance: .defaultFallback, rgba: nil)
    }
}

extension ReelEngine.SubtitleDecoder {
    /// Preserves the PCS clock and SPU commands before the playback conversion to MediaTime.
    func extractDisplay(
        _ bytes: [UInt8], pts: Int64, dvd: Bool, videoCanvas: VideoSize?, palette: DVDPalette?
    ) throws -> BitmapSubtitleCue? {
        let metadata = try dvd ? BitmapDisplayMetadata.dvd(bytes) : BitmapDisplayMetadata.pgs(bytes)
        let source = SubtitleSourcePacket(data: Data(bytes), pts: pts, duration: 0)
        let display = try decodeBitmap(source)
        let canvas = metadata.canvas ?? canvasSize.map { VideoSize(width: $0.width, height: $0.height) } ?? videoCanvas
        guard let canvas else { throw BitmapSubtitleError.invalidBitmap }
        try BitmapDisplayMetadata.validate(canvas.width, canvas.height)
        let objects = try (display?.rects ?? []).enumerated().map { index, rect in
            try Task.checkCancellation()
            let forcedIndex = dvd ? 0 : index
            guard forcedIndex < metadata.forced.count else { throw BitmapSubtitleError.invalidBitmap }
            return try BitmapSubtitleObject(rect, forced: metadata.forced[forcedIndex], canvas: canvas)
        }
        if !dvd, objects.count != metadata.forced.count { throw BitmapSubtitleError.invalidBitmap }
        if dvd, display == nil, metadata.stopOffset == nil { return nil }
        func time(_ offset: Int64) throws -> RationalTime {
            if offset == 0 { return RationalTime(rawPTS: pts, timebase: timeBase) }
            let ticks = Int128(pts) * Int128(timeBase.num) * 90_000
            let scale = Int128(timeBase.den)
            guard scale > 0, ticks % scale == 0, let stamp = Int64(exactly: ticks / scale + Int128(offset)) else {
                throw BitmapSubtitleError.invalidBitmap
            }
            return RationalTime(rawPTS: stamp, timebase: Rational(1, 90_000))
        }
        let start = objects.isEmpty ? metadata.stopOffset ?? metadata.startOffset : metadata.startOffset
        return try BitmapSubtitleCue(
            startTime: time(start), endTime: metadata.stopOffset.map(time), canvasSize: canvas, objects: objects,
            dvdCLUTProvenance: palette?.provenance, dvdPaletteRGBA: palette?.rgba
        )
    }
}

extension BitmapSubtitleObject {
    init(_ decoded: BitmapSubtitleRect, forced: Bool, canvas: VideoSize) throws {
        let rect = decoded.rect
        try BitmapDisplayMetadata.validate(rect.width, rect.height)
        let image = decoded.image
        let stride = image.bytesPerRow
        guard rect.x >= 0, rect.y >= 0, rect.maxX <= canvas.width, rect.maxY <= canvas.height,
              image.width == rect.width, image.height == rect.height, image.bitsPerPixel == 32,
              stride >= rect.width * 4, let data = image.dataProvider?.data,
              CFDataGetLength(data) / stride >= rect.height, let base = CFDataGetBytePtr(data) else {
            throw BitmapSubtitleError.invalidBitmap
        }
        var pixels = Data(count: rect.width * rect.height * 4)
        try pixels.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for row in 0..<rect.height {
                try Task.checkCancellation()
                let source = base.advanced(by: row * stride)
                let destination = row * rect.width * 4
                for column in 0..<rect.width {
                    let offset = column * 4
                    buffer[destination + offset] = source[offset + 2]
                    buffer[destination + offset + 1] = source[offset + 1]
                    buffer[destination + offset + 2] = source[offset]
                    buffer[destination + offset + 3] = source[offset + 3]
                }
            }
        }
        self.init(isForced: forced, placementRect: CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height),
                  bytesPerRow: rect.width * 4, rgba: pixels)
    }
}
