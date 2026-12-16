import CoreGraphics
import CoreVideo
import CReelDeps
import Foundation
import IOSurface
import ReelCore
import ReelEngine

/// Zero-copy native YCbCr frame snapshot with lazy CPU BGRA/CGImage conversion and deterministic luma checksum.
public struct TappedVideoFrame: Sendable {
    /// The decoder's native, IOSurface-backed pixel buffer (bi-planar YCbCr for most streams). Read only.
    public let pixelBuffer: CVReadOnlyPixelBuffer
    /// Exact presentation time of the frame.
    public let pts: RationalTime
    /// Frame duration, when known.
    public let duration: RationalTime?
    /// Source frame metadata as decoded.
    public let metadata: FrameMetadata
    /// Colorimetry after the controller's ``ColorOverride``, used by ``makeBGRA()`` and ``makeCGImage()``.
    public let effectiveColorMetadata: ColorMetadata
    /// Which decoder produced the frame (VideoToolbox or software).
    public let decoderKind: VideoDecoderKind
    /// Seek generation that produced the frame.
    public let generation: UInt64
    /// Field order of the stream.
    public let fieldOrder: FieldOrder

    /// Creates a frame snapshot.
    public init(
        pixelBuffer: CVReadOnlyPixelBuffer,
        pts: RationalTime,
        duration: RationalTime?,
        metadata: FrameMetadata,
        effectiveColorMetadata: ColorMetadata,
        decoderKind: VideoDecoderKind,
        generation: UInt64,
        fieldOrder: FieldOrder
    ) {
        self.pixelBuffer = pixelBuffer
        self.pts = pts
        self.duration = duration
        self.metadata = metadata
        self.effectiveColorMetadata = effectiveColorMetadata
        self.decoderKind = decoderKind
        self.generation = generation
        self.fieldOrder = fieldOrder
    }

    /// Convenience alias for `effectiveColorMetadata`.
    public var color: ColorMetadata { effectiveColorMetadata }
    /// Pixel buffer width in pixels.
    public var width: Int { pixelBuffer.withUnsafeBuffer { CVPixelBufferGetWidth($0) } }
    /// Pixel buffer height in pixels.
    public var height: Int { pixelBuffer.withUnsafeBuffer { CVPixelBufferGetHeight($0) } }
    /// Core Video pixel format FourCC of ``pixelBuffer``.
    public var pixelFormat: OSType { pixelBuffer.withUnsafeBuffer { CVPixelBufferGetPixelFormatType($0) } }
    /// True when the frame or its stream is flagged interlaced.
    public var isInterlaced: Bool { metadata.isSourceInterlaced }

    /// Boxes a freshly created, unshared `CVPixelBuffer` across `withUnsafeBuffer`'s `sending` boundary.
    private struct FreshPixelBuffer: @unchecked Sendable {
        nonisolated(unsafe) let value: CVPixelBuffer
    }

    /// Lazily converts the native YCbCr pixel buffer into an 8-bit `32BGRA` `CVPixelBuffer`
    /// (`IOSurface`-backed, Metal-compatible), strictly honoring `effectiveColorMetadata`
    /// (BT.601 / BT.709 / BT.2020 matrix and limited vs. full range). Never runs until called.
    public func makeBGRA() throws -> CVPixelBuffer {
        try pixelBuffer.withUnsafeBuffer { source in
            FreshPixelBuffer(value: try Self.convertToBGRA(source: source, color: effectiveColorMetadata))
        }.value
    }

    /// Lazily renders the frame into a `CGImage`, strictly honoring `effectiveColorMetadata`.
    /// Un-overridden HDR (PQ/HLG) frames tone-map to SDR sRGB through `HDRToneMapper`.
    /// Never runs until called.
    public func makeCGImage() throws -> CGImage {
        if effectiveColorMetadata.isHDRTransfer, effectiveColorMetadata == metadata.color {
            return try HDRToneMapper.sdrImage(pixelBuffer)
        }
        let bgra = try makeBGRA()
        let width = CVPixelBufferGetWidth(bgra)
        let height = CVPixelBufferGetHeight(bgra)
        guard width > 0, height > 0 else {
            throw EngineError.decoderFailed("Cannot build CGImage from empty buffer")
        }
        guard CVPixelBufferLockBaseAddress(bgra, .readOnly) == kCVReturnSuccess else {
            throw EngineError.decoderFailed("Failed to lock BGRA pixel buffer")
        }
        defer { CVPixelBufferUnlockBaseAddress(bgra, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(bgra) else {
            throw EngineError.decoderFailed("Missing BGRA base address")
        }
        let srcStride = CVPixelBufferGetBytesPerRow(bgra)
        let dstStride = width * 4
        var copied = Data(count: dstStride * height)
        copied.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return }
            for row in 0..<height {
                memcpy(dstBase.advanced(by: row * dstStride), base.advanced(by: row * srcStride), dstStride)
            }
        }
        guard let provider = CGDataProvider(data: copied as CFData) else {
            throw EngineError.decoderFailed("Failed to create CGDataProvider for BGRA frame")
        }
        let colorSpace = effectiveColorMetadata.cgColorSpace(width: width, height: height)
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: dstStride,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            throw EngineError.decoderFailed("Failed to construct CGImage from BGRA frame")
        }
        return image
    }

    /// Fast deterministic 64-bit FNV-1a checksum over the active luma plane bytes, respecting row stride.
    public func lumaChecksum() -> UInt64 {
        PsychoFrameTools.lumaChecksum(of: pixelBuffer)
    }

    private static func convertToBGRA(source: CVPixelBuffer, color: ColorMetadata) throws -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        guard width > 0, height > 0 else {
            throw EngineError.decoderFailed("Cannot convert empty pixel buffer to BGRA")
        }
        let cvFormat = CVPixelBufferGetPixelFormatType(source)
        guard let srcAVFormat = avPixelFormat(for: cvFormat) else {
            throw EngineError.unsupportedCodec("Unsupported pixel format for BGRA conversion: \(cvFormat)")
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: CVPixelBuffer?
        let createStatus = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &created
        )
        guard createStatus == kCVReturnSuccess, let target = created else {
            throw EngineError.decoderFailed("Failed to allocate BGRA CVPixelBuffer (status \(createStatus))")
        }
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else {
            throw EngineError.decoderFailed("Failed to lock source YCbCr pixel buffer")
        }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(target, []) == kCVReturnSuccess else {
            throw EngineError.decoderFailed("Failed to lock target BGRA pixel buffer")
        }
        defer { CVPixelBufferUnlockBaseAddress(target, []) }

        guard let dstBase = CVPixelBufferGetBaseAddress(target)?.assumingMemoryBound(to: UInt8.self) else {
            throw EngineError.decoderFailed("Missing target BGRA base address")
        }
        let dstStride = CVPixelBufferGetBytesPerRow(target)

        if srcAVFormat == AV_PIX_FMT_BGRA {
            guard let srcBase = CVPixelBufferGetBaseAddress(source) else {
                throw EngineError.decoderFailed("Missing source BGRA base address")
            }
            let srcStride = CVPixelBufferGetBytesPerRow(source)
            let rowBytes = min(srcStride, dstStride, width * 4)
            for row in 0..<height {
                memcpy(dstBase.advanced(by: row * dstStride), srcBase.advanced(by: row * srcStride), rowBytes)
            }
            attachOutputColor(color, to: target)
            return target
        }

        let flags = Int32(SWS_BILINEAR.rawValue | SWS_ACCURATE_RND.rawValue | SWS_FULL_CHR_H_INT.rawValue)
        guard let sws = sws_getContext(
            Int32(width), Int32(height), srcAVFormat,
            Int32(width), Int32(height), AV_PIX_FMT_BGRA,
            flags, nil, nil, nil
        ) else {
            throw EngineError.decoderFailed("Failed to create swscale context for BGRA conversion")
        }
        defer { sws_freeContext(sws) }

        let colorspace = color.swsColorspace(width: width, height: height)
        let srcRange: Int32 = color.effectiveIsFullRange(pixelFormat: cvFormat) ? 1 : 0
        if let coefficients = sws_getCoefficients(colorspace) {
            _ = sws_setColorspaceDetails(sws, coefficients, srcRange, coefficients, 1, 0, 1 << 16, 1 << 16)
        }

        let planeCount = CVPixelBufferGetPlaneCount(source)
        guard planeCount >= 2,
              let yPtr = CVPixelBufferGetBaseAddressOfPlane(source, 0)?.assumingMemoryBound(to: UInt8.self),
              let uvPtr = CVPixelBufferGetBaseAddressOfPlane(source, 1)?.assumingMemoryBound(to: UInt8.self) else {
            throw EngineError.decoderFailed("Expected bi-planar YCbCr source buffer")
        }
        let srcSlices: [UnsafePointer<UInt8>?] = [UnsafePointer(yPtr), UnsafePointer(uvPtr), nil, nil]
        let srcStrides: [Int32] = [
            Int32(CVPixelBufferGetBytesPerRowOfPlane(source, 0)),
            Int32(CVPixelBufferGetBytesPerRowOfPlane(source, 1)),
            0, 0,
        ]
        var dstSlices: [UnsafeMutablePointer<UInt8>?] = [dstBase, nil, nil, nil]
        var dstStrides: [Int32] = [Int32(dstStride), 0, 0, 0]
        let scaled = sws_scale(sws, srcSlices, srcStrides, 0, Int32(height), &dstSlices, &dstStrides)
        guard scaled > 0 else {
            throw EngineError.decoderFailed("sws_scale failed converting YCbCr to BGRA")
        }
        attachOutputColor(color, to: target)
        return target
    }

    private static func attachOutputColor(_ color: ColorMetadata, to target: CVPixelBuffer) {
        if let primaries = color.cvPrimariesAttachment {
            CVBufferSetAttachment(target, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
        }
        if let transfer = color.cvTransferAttachment {
            CVBufferSetAttachment(target, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
            if let name = color.transferFunction, let gamma = ColorOverride.Transfer(rawValue: name)?.gammaLevel {
                CVBufferSetAttachment(target, kCVImageBufferGammaLevelKey, gamma as CFNumber, .shouldPropagate)
            }
        }
    }

    private static func avPixelFormat(for cvFormat: OSType) -> AVPixelFormat? {
        switch cvFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            AV_PIX_FMT_NV12
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            AV_PIX_FMT_P010LE
        case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
            AV_PIX_FMT_NV16
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            AV_PIX_FMT_P210LE
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
            AV_PIX_FMT_NV24
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            AV_PIX_FMT_P410LE
        case kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange:
            AV_PIX_FMT_P216LE
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
            AV_PIX_FMT_P416LE
        case kCVPixelFormatType_32BGRA:
            AV_PIX_FMT_BGRA
        default:
            nil
        }
    }
}

extension PsychoFrameTools {
    /// Deterministic 64-bit FNV-1a checksum over the active luma plane bytes, respecting row stride.
    public static func lumaChecksum(of pixelBuffer: CVReadOnlyPixelBuffer) -> UInt64 {
        pixelBuffer.withUnsafeBuffer { lumaChecksum(of: $0) }
    }

    /// Deterministic 64-bit FNV-1a checksum over the active luma plane bytes, respecting row stride.
    public static func lumaChecksum(of buffer: CVPixelBuffer) -> UInt64 {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return 0 }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3

        @inline(__always)
        func mix(_ value: UInt64) {
            var v = value
            for _ in 0..<8 {
                hash ^= v & 0xff
                hash &*= prime
                v >>= 8
            }
        }

        let format = CVPixelBufferGetPixelFormatType(buffer)
        let planeCount = CVPixelBufferGetPlaneCount(buffer)
        if planeCount > 0 {
            let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            guard width > 0, height > 0, let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return 0 }
            let bytesPerSample = lumaBytesPerSample(for: format)
            let activeRowBytes = min(stride, width * bytesPerSample)
            mix(UInt64(width))
            mix(UInt64(height))
            mix(UInt64(bytesPerSample))
            for row in 0..<height {
                let ptr = base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
                let slice = UnsafeBufferPointer(start: ptr, count: activeRowBytes)
                for byte in slice {
                    hash ^= UInt64(byte)
                    hash &*= prime
                }
            }
            return hash
        } else {
            let width = CVPixelBufferGetWidth(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            guard width > 0, height > 0, let base = CVPixelBufferGetBaseAddress(buffer) else { return 0 }
            let activeRowBytes = min(stride, width * 4)
            mix(UInt64(width))
            mix(UInt64(height))
            mix(4)
            for row in 0..<height {
                let ptr = base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
                let slice = UnsafeBufferPointer(start: ptr, count: activeRowBytes)
                for byte in slice {
                    hash ^= UInt64(byte)
                    hash &*= prime
                }
            }
            return hash
        }
    }

    private static func lumaBytesPerSample(for format: OSType) -> Int {
        switch format {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
            2
        default:
            1
        }
    }
}
