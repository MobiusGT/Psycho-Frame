import CReelDeps
import Darwin
import Foundation
import ReelCore

/// Lightweight Matroska/WebM `Tracks` header parser that recovers exact `mpv`/IINA
/// (`--demuxer-mkv-crop-compat=yes`) pixel aspect ratios when `PixelCrop*` is present.
///
/// FFmpeg's `libavformat/matroskadec.c` computes `st->sample_aspect_ratio` against
/// `cropped_width x cropped_height` (`(H_crop * DisplayWidth) / (W_crop * DisplayHeight)`),
/// which stretches real-world MKVToolNix files whose `DisplayWidth`/`DisplayHeight` remain
/// at uncropped `PixelWidth`/`PixelHeight` back into the uncropped aspect ratio.
/// `mpv` and IINA compute PAR from uncropped `PixelWidth x PixelHeight` before applying crop.
package enum MatroskaVideoGeometry {
    package struct VideoTrackHeader: Sendable, Equatable {
        package var trackNumber: UInt64
        package var pixelWidth: UInt64
        package var pixelHeight: UInt64
        package var displayWidth: UInt64?
        package var displayHeight: UInt64?
        package var displayUnit: UInt64
        package var cropTop: UInt64
        package var cropBottom: UInt64
        package var cropLeft: UInt64
        package var cropRight: UInt64
        package var stereoMode: UInt64

        package init(
            trackNumber: UInt64 = 0,
            pixelWidth: UInt64,
            pixelHeight: UInt64,
            displayWidth: UInt64? = nil,
            displayHeight: UInt64? = nil,
            displayUnit: UInt64 = 0,
            cropTop: UInt64 = 0,
            cropBottom: UInt64 = 0,
            cropLeft: UInt64 = 0,
            cropRight: UInt64 = 0,
            stereoMode: UInt64 = 0
        ) {
            self.trackNumber = trackNumber
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.displayWidth = displayWidth
            self.displayHeight = displayHeight
            self.displayUnit = displayUnit
            self.cropTop = cropTop
            self.cropBottom = cropBottom
            self.cropLeft = cropLeft
            self.cropRight = cropRight
            self.stereoMode = stereoMode
        }
    }

    // Matroska / EBML element IDs (with VINT marker bits retained).
    private static let ebmlID: UInt32 = 0x1A45_DFA3
    private static let segmentID: UInt32 = 0x1853_8067
    private static let seekHeadID: UInt32 = 0x114D_9B74
    private static let seekID: UInt32 = 0x4DBB
    private static let seekElementID: UInt32 = 0x53AB
    private static let seekPositionID: UInt32 = 0x53AC
    private static let tracksID: UInt32 = 0x1654_AE6B
    private static let clusterID: UInt32 = 0x1F43_B675
    private static let trackEntryID: UInt32 = 0xAE
    private static let trackNumberID: UInt32 = 0xD7
    private static let trackTypeID: UInt32 = 0x83
    private static let videoID: UInt32 = 0xE0
    private static let pixelWidthID: UInt32 = 0xB0
    private static let pixelHeightID: UInt32 = 0xBA
    private static let displayWidthID: UInt32 = 0x54B0
    private static let displayHeightID: UInt32 = 0x54BA
    private static let displayUnitID: UInt32 = 0x54B2
    private static let pixelCropBottomID: UInt32 = 0x54AA
    private static let pixelCropTopID: UInt32 = 0x54BB
    private static let pixelCropLeftID: UInt32 = 0x54CC
    private static let pixelCropRightID: UInt32 = 0x54DD
    private static let stereoModeID: UInt32 = 0x53B8

    private static let maxTopLevelElements = 64
    private static let maxSeekHeadBytes: Int64 = 1 << 20
    private static let maxTracksBytes: Int64 = 4 << 20

    /// Computes exact `mpv` / IINA (`crop_compat = true`) pixel aspect ratio from uncropped
    /// `PixelWidth x PixelHeight` against container `DisplayWidth`/`DisplayHeight` before cropping.
    /// Returns `nil` when `displayUnit >= 4` (`UNKNOWN`) or required dimensions are invalid/absent.
    package static func pixelAspectRatio(for header: VideoTrackHeader) -> Rational? {
        guard header.pixelWidth > 0, header.pixelHeight > 0 else { return nil }
        guard header.displayUnit < 4 else { return nil }

        let dw: UInt64
        let dh: UInt64
        if header.displayUnit == 0 {
            // DisplayUnit == 0 (pixels): omitted display dimension defaults to uncropped pixel dimension
            // (matching mpv's demux_mkv.c crop_compat=yes).
            dw = (header.displayWidth ?? 0) > 0 ? (header.displayWidth ?? header.pixelWidth) : header.pixelWidth
            dh = (header.displayHeight ?? 0) > 0 ? (header.displayHeight ?? header.pixelHeight) : header.pixelHeight
        } else {
            // Centimeters (1), inches (2), or display aspect ratio (3): require both positive.
            guard let explicitW = header.displayWidth, explicitW > 0,
                  let explicitH = header.displayHeight, explicitH > 0 else {
                return nil
            }
            dw = explicitW
            dh = explicitH
        }

        let (mulW, mulH) = stereoDisplayMultiplier(header.stereoMode)
        let num = reduceToPositiveInt64(
            numerator: (header.pixelHeight, dw, mulW),
            denominator: (header.pixelWidth, dh, mulH)
        )
        guard let (n, d) = num, n > 0, d > 0 else { return nil }
        var reducedNum: Int32 = 0
        var reducedDen: Int32 = 0
        av_reduce(&reducedNum, &reducedDen, n, d, Int64(Int32.max))
        guard reducedNum > 0, reducedDen > 0 else { return nil }
        return Rational(reducedNum, reducedDen)
    }

    /// Normalizes `st->sample_aspect_ratio` on cropped Matroska/WebM video streams to exact
    /// uncropped `mpv`/IINA PAR. Zero I/O when the file is not Matroska/WebM or has no `PixelCrop*`.
    static func normalizePixelAspect(in context: UnsafeMutablePointer<AVFormatContext>, url: URL) {
        guard let rawName = context.pointee.iformat?.pointee.name else { return }
        let formatName = String(cString: rawName)
        guard formatName.contains("matroska") || formatName == "webm" else { return }

        let streamCount = Int(context.pointee.nb_streams)
        guard streamCount > 0, let streamArray = context.pointee.streams else { return }

        var videoStreams: [(stream: UnsafeMutablePointer<AVStream>, crop: (top: UInt64, bottom: UInt64, left: UInt64, right: UInt64)?)] = []
        var hasCroppedVideo = false
        for index in 0..<streamCount {
            guard let stream = streamArray[index], let par = stream.pointee.codecpar else { continue }
            guard par.pointee.codec_type == AVMEDIA_TYPE_VIDEO,
                  (stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC) == 0 else { continue }
            let crop = frameCropping(par.pointee)
            if crop != nil { hasCroppedVideo = true }
            videoStreams.append((stream, crop))
        }
        guard hasCroppedVideo else { return }

        let headers = readVideoTrackHeaders(from: url)
        guard !headers.isEmpty else { return }

        var matchedHeaderIndices: Set<Int> = []
        for (videoOrdinal, item) in videoStreams.enumerated() {
            guard let crop = item.crop else { continue }
            let par = item.stream.pointee.codecpar.pointee
            let codedW = UInt64(max(0, par.width))
            let codedH = UInt64(max(0, par.height))
            let matchedIndex = findMatchingHeader(
                headers: headers,
                preferredOrdinal: videoOrdinal,
                codedWidth: codedW,
                codedHeight: codedH,
                crop: crop,
                excluding: matchedHeaderIndices
            )
            guard let matchedIndex else { continue }
            matchedHeaderIndices.insert(matchedIndex)
            guard let ratio = pixelAspectRatio(for: headers[matchedIndex]) else { continue }
            item.stream.pointee.sample_aspect_ratio = AVRational(num: ratio.num, den: ratio.den)
        }
    }

    /// Reads all video `TrackEntry` headers from a Matroska/WebM file without scanning Clusters.
    package static func readVideoTrackHeaders(from url: URL) -> [VideoTrackHeader] {
        guard url.isFileURL else { return [] }
        let path = url.path(percentEncoded: false)
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else { return [] }
        let fileSize = Int64(st.st_size)

        guard let segment = findSegment(fd: fd, fileSize: fileSize) else { return [] }
        guard let tracksData = locateTracksPayload(fd: fd, segmentStart: segment.dataStart, segmentEnd: segment.dataEnd, fileSize: fileSize) else {
            return []
        }
        return parseTracksPayload(tracksData)
    }

    // MARK: - Matching & Arithmetic

    private static func frameCropping(_ par: AVCodecParameters) -> (top: UInt64, bottom: UInt64, left: UInt64, right: UInt64)? {
        guard let side = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_FRAME_CROPPING),
              side.pointee.size >= 16, let bytes = side.pointee.data else { return nil }
        func inset(_ offset: Int) -> UInt64 {
            UInt64(UInt32(littleEndian: UnsafeRawPointer(bytes).loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        }
        let top = inset(0)
        let bottom = inset(4)
        let left = inset(8)
        let right = inset(12)
        guard top > 0 || bottom > 0 || left > 0 || right > 0 else { return nil }
        return (top, bottom, left, right)
    }

    private static func findMatchingHeader(
        headers: [VideoTrackHeader],
        preferredOrdinal: Int,
        codedWidth: UInt64,
        codedHeight: UInt64,
        crop: (top: UInt64, bottom: UInt64, left: UInt64, right: UInt64),
        excluding used: Set<Int>
    ) -> Int? {
        func matches(_ header: VideoTrackHeader) -> Bool {
            header.pixelWidth == codedWidth
                && header.pixelHeight == codedHeight
                && header.cropTop == crop.top
                && header.cropBottom == crop.bottom
                && header.cropLeft == crop.left
                && header.cropRight == crop.right
        }
        if preferredOrdinal < headers.count, !used.contains(preferredOrdinal), matches(headers[preferredOrdinal]) {
            return preferredOrdinal
        }
        return headers.indices.first { !used.contains($0) && matches(headers[$0]) }
    }

    private static func stereoDisplayMultiplier(_ stereoMode: UInt64) -> (width: UInt64, height: UInt64) {
        switch stereoMode {
        case 1, 6, 7, 11:
            return (2, 1)
        case 2, 3, 8, 9:
            return (1, 2)
        default:
            return (1, 1)
        }
    }

    /// Reduces `(a1 * a2 * a3) / (b1 * b2 * b3)` cleanly in `UInt128` before narrowing to `Int64`.
    private static func reduceToPositiveInt64(
        numerator: (UInt64, UInt64, UInt64),
        denominator: (UInt64, UInt64, UInt64)
    ) -> (Int64, Int64)? {
        var nums = [numerator.0, numerator.1, numerator.2]
        var dens = [denominator.0, denominator.1, denominator.2]
        for i in nums.indices {
            guard nums[i] > 0 else { return nil }
            for j in dens.indices {
                guard dens[j] > 0 else { return nil }
                let g = gcd(nums[i], dens[j])
                if g > 1 {
                    nums[i] /= g
                    dens[j] /= g
                }
            }
        }
        var n: UInt128 = UInt128(nums[0]) * UInt128(nums[1]) * UInt128(nums[2])
        var d: UInt128 = UInt128(dens[0]) * UInt128(dens[1]) * UInt128(dens[2])
        guard n > 0, d > 0 else { return nil }
        let g = gcd128(n, d)
        if g > 1 {
            n /= g
            d /= g
        }
        let maxSigned = UInt128(Int64.max)
        while n > maxSigned || d > maxSigned {
            n >>= 1
            d >>= 1
        }
        guard n > 0, d > 0 else { return nil }
        return (Int64(n), Int64(d))
    }

    private static func gcd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        var x = a
        var y = b
        while y != 0 {
            let r = x % y
            x = y
            y = r
        }
        return x
    }

    private static func gcd128(_ a: UInt128, _ b: UInt128) -> UInt128 {
        var x = a
        var y = b
        while y != 0 {
            let r = x % y
            x = y
            y = r
        }
        return x
    }

    // MARK: - EBML Navigation

    private static func findSegment(fd: Int32, fileSize: Int64) -> (dataStart: Int64, dataEnd: Int64)? {
        guard let ebml = readElementHeader(fd: fd, at: 0, limit: fileSize),
              ebml.id == ebmlID, let ebmlSize = ebml.size, ebmlSize >= 0,
              ebmlSize <= fileSize - Int64(ebml.headerLength) else { return nil }
        var offset = Int64(ebml.headerLength) + ebmlSize
        var visited = 0
        while offset < fileSize, visited < 8,
              let header = readElementHeader(fd: fd, at: offset, limit: fileSize) {
            visited += 1
            let dataStart = offset + Int64(header.headerLength)
            if header.id == segmentID {
                let dataEnd = header.size.map {
                    $0 >= 0 && $0 <= fileSize - dataStart ? dataStart + $0 : fileSize
                } ?? fileSize
                return (dataStart, dataEnd)
            }
            guard let size = header.size, size >= 0, size <= fileSize - dataStart else { return nil }
            offset = dataStart + size
        }
        return nil
    }

    private static func locateTracksPayload(
        fd: Int32,
        segmentStart: Int64,
        segmentEnd: Int64,
        fileSize: Int64
    ) -> [UInt8]? {
        let bound = min(segmentEnd, fileSize)
        var offset = segmentStart
        var seekTracksPositions: [Int64] = []
        var secondarySeekHeadPositions: [Int64] = []

        for _ in 0..<maxTopLevelElements {
            guard offset < bound,
                  let header = readElementHeader(fd: fd, at: offset, limit: bound) else { break }
            let dataStart = offset + Int64(header.headerLength)
            if header.id == tracksID {
                guard let size = header.size, size > 0, size <= maxTracksBytes else { return nil }
                return preadBytes(fd: fd, at: dataStart, count: Int(size))
            }
            if header.id == clusterID {
                break
            }
            if header.id == seekHeadID, let size = header.size, size > 0, size <= maxSeekHeadBytes,
               let payload = preadBytes(fd: fd, at: dataStart, count: Int(size)) {
                collectSeekEntries(
                    from: payload,
                    segmentStart: segmentStart,
                    bound: bound,
                    tracksPositions: &seekTracksPositions,
                    seekHeadPositions: &secondarySeekHeadPositions
                )
            }
            guard let size = header.size, size >= 0, size <= bound - dataStart else { break }
            offset = dataStart + size
        }

        // Follow Tracks position discovered in primary SeekHead.
        for pos in seekTracksPositions {
            if let payload = readTracksAt(fd: fd, offset: pos, bound: bound) {
                return payload
            }
        }

        // Follow at most one level of secondary SeekHead (MKVToolNix end-of-file meta seek).
        var chainedTracksPositions: [Int64] = []
        var ignoredSeekHeads: [Int64] = []
        for pos in secondarySeekHeadPositions.prefix(2) {
            guard pos >= segmentStart, pos < bound,
                  let header = readElementHeader(fd: fd, at: pos, limit: bound),
                  header.id == seekHeadID,
                  let size = header.size, size > 0, size <= maxSeekHeadBytes,
                  let payload = preadBytes(fd: fd, at: pos + Int64(header.headerLength), count: Int(size)) else {
                continue
            }
            collectSeekEntries(
                from: payload,
                segmentStart: segmentStart,
                bound: bound,
                tracksPositions: &chainedTracksPositions,
                seekHeadPositions: &ignoredSeekHeads
            )
        }
        for pos in chainedTracksPositions {
            if let payload = readTracksAt(fd: fd, offset: pos, bound: bound) {
                return payload
            }
        }
        return nil
    }

    private static func readTracksAt(fd: Int32, offset: Int64, bound: Int64) -> [UInt8]? {
        guard offset >= 0, offset < bound,
              let header = readElementHeader(fd: fd, at: offset, limit: bound),
              header.id == tracksID,
              let size = header.size, size > 0, size <= maxTracksBytes else { return nil }
        return preadBytes(fd: fd, at: offset + Int64(header.headerLength), count: Int(size))
    }

    private static func collectSeekEntries(
        from payload: [UInt8],
        segmentStart: Int64,
        bound: Int64,
        tracksPositions: inout [Int64],
        seekHeadPositions: inout [Int64]
    ) {
        var cursor = 0
        while cursor < payload.count,
              let header = parseElementHeader(payload, at: cursor),
              let size = header.size, size >= 0 {
            let start = cursor + header.headerLength
            let end = start + Int(min(Int64(payload.count - start), size))
            cursor = end
            guard header.id == seekID else { continue }
            var targetID: UInt32?
            var targetPos: UInt64?
            var inner = start
            while inner < end,
                  let child = parseElementHeader(payload, at: inner),
                  let childSize = child.size, childSize >= 0 {
                let cStart = inner + child.headerLength
                let cEnd = cStart + Int(min(Int64(end - cStart), childSize))
                inner = cEnd
                if child.id == seekElementID, cEnd - cStart >= 1, cEnd - cStart <= 4 {
                    var value: UInt32 = 0
                    for b in payload[cStart..<cEnd] { value = (value << 8) | UInt32(b) }
                    targetID = value
                } else if child.id == seekPositionID {
                    targetPos = parseUInt(payload[cStart..<cEnd])
                }
            }
            guard let targetID, let relPos = targetPos,
                  let relSigned = Int64(exactly: relPos),
                  relSigned >= 0, segmentStart <= bound - relSigned else { continue }
            let absPos = segmentStart + relSigned
            if targetID == tracksID {
                tracksPositions.append(absPos)
            } else if targetID == seekHeadID {
                seekHeadPositions.append(absPos)
            }
        }
    }

    // MARK: - Tracks Parsing

    private static func parseTracksPayload(_ bytes: [UInt8]) -> [VideoTrackHeader] {
        var results: [VideoTrackHeader] = []
        var cursor = 0
        while cursor < bytes.count,
              let header = parseElementHeader(bytes, at: cursor),
              let size = header.size, size >= 0 {
            let start = cursor + header.headerLength
            let end = start + Int(min(Int64(bytes.count - start), size))
            cursor = end
            guard header.id == trackEntryID else { continue }
            if let video = parseTrackEntry(bytes[start..<end]) {
                results.append(video)
            }
        }
        return results
    }

    private static func parseTrackEntry(_ slice: ArraySlice<UInt8>) -> VideoTrackHeader? {
        let bytes = Array(slice)
        var trackNumber: UInt64 = 0
        var trackType: UInt64 = 0
        var videoSlice: ArraySlice<UInt8>?

        var cursor = 0
        while cursor < bytes.count,
              let header = parseElementHeader(bytes, at: cursor),
              let size = header.size, size >= 0 {
            let start = cursor + header.headerLength
            let end = start + Int(min(Int64(bytes.count - start), size))
            cursor = end
            switch header.id {
            case trackNumberID:
                trackNumber = parseUInt(bytes[start..<end]) ?? 0
            case trackTypeID:
                trackType = parseUInt(bytes[start..<end]) ?? 0
            case videoID:
                videoSlice = bytes[start..<end]
            default:
                break
            }
        }
        guard trackType == 1, let videoSlice else { return nil }
        return parseVideoElement(Array(videoSlice), trackNumber: trackNumber)
    }

    private static func parseVideoElement(_ bytes: [UInt8], trackNumber: UInt64) -> VideoTrackHeader {
        var result = VideoTrackHeader(trackNumber: trackNumber, pixelWidth: 0, pixelHeight: 0)
        var cursor = 0
        while cursor < bytes.count,
              let header = parseElementHeader(bytes, at: cursor),
              let size = header.size, size >= 0 {
            let start = cursor + header.headerLength
            let end = start + Int(min(Int64(bytes.count - start), size))
            cursor = end
            guard let value = parseUInt(bytes[start..<end]) else { continue }
            switch header.id {
            case pixelWidthID: result.pixelWidth = value
            case pixelHeightID: result.pixelHeight = value
            case displayWidthID: result.displayWidth = value
            case displayHeightID: result.displayHeight = value
            case displayUnitID: result.displayUnit = value
            case pixelCropTopID: result.cropTop = value
            case pixelCropBottomID: result.cropBottom = value
            case pixelCropLeftID: result.cropLeft = value
            case pixelCropRightID: result.cropRight = value
            case stereoModeID: result.stereoMode = value
            default: break
            }
        }
        return result
    }

    // MARK: - Low-Level EBML Primitives

    private static func readElementHeader(
        fd: Int32,
        at offset: Int64,
        limit: Int64
    ) -> (id: UInt32, size: Int64?, headerLength: Int)? {
        guard offset >= 0, offset < limit else { return nil }
        let count = Int(min(12, limit - offset))
        guard let bytes = preadBytes(fd: fd, at: offset, count: count) else { return nil }
        return parseElementHeader(bytes, at: 0)
    }

    private static func parseElementHeader(
        _ bytes: [UInt8],
        at offset: Int
    ) -> (id: UInt32, size: Int64?, headerLength: Int)? {
        guard offset < bytes.count else { return nil }
        let firstID = bytes[offset]
        guard firstID != 0 else { return nil }
        let idLength = firstID.leadingZeroBitCount + 1
        guard idLength <= 4, offset + idLength < bytes.count else { return nil }
        var id: UInt32 = 0
        for index in offset..<(offset + idLength) {
            id = (id << 8) | UInt32(bytes[index])
        }
        let sizeStart = offset + idLength
        let firstSize = bytes[sizeStart]
        guard firstSize != 0 else { return nil }
        let sizeLength = firstSize.leadingZeroBitCount + 1
        guard sizeLength <= 8, sizeStart + sizeLength <= bytes.count else { return nil }
        let mask = UInt64(0xFF >> sizeLength)
        var size = UInt64(firstSize) & mask
        var allOnes = size == mask
        for index in (sizeStart + 1)..<(sizeStart + sizeLength) {
            let byte = bytes[index]
            size = (size << 8) | UInt64(byte)
            allOnes = allOnes && byte == 0xFF
        }
        let knownSize = allOnes ? nil : Int64(exactly: size)
        return (id, knownSize, idLength + sizeLength)
    }

    private static func parseUInt(_ slice: ArraySlice<UInt8>) -> UInt64? {
        guard slice.count <= 8 else { return nil }
        var value: UInt64 = 0
        for byte in slice {
            value = (value << 8) | UInt64(byte)
        }
        return value
    }

    private static func preadBytes(fd: Int32, at offset: Int64, count: Int) -> [UInt8]? {
        guard count > 0, offset >= 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: count)
        var total = 0
        while total < count {
            let got = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.pread(fd, base.advanced(by: total), count - total, off_t(offset) + off_t(total))
            }
            if got <= 0 {
                if got < 0 && errno == EINTR { continue }
                return total > 0 ? Array(buffer.prefix(total)) : nil
            }
            total += got
        }
        return buffer
    }
}
