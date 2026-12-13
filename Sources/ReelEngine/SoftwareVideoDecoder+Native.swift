import CoreVideo
import CReelDeps
import ReelCore

extension SoftwareVideoDecoder {
    package struct Options: Sendable {
        package var raw = false
        package var inspect = false
        package var poolAllocationThreshold: Int = SoftwareVideoDecoder.poolAllocationThreshold
        package var measureTiming = false

        package init(
            raw: Bool = false,
            inspect: Bool = false,
            poolAllocationThreshold: Int = SoftwareVideoDecoder.poolAllocationThreshold,
            measureTiming: Bool = false
        ) {
            self.raw = raw
            self.inspect = inspect
            self.poolAllocationThreshold = poolAllocationThreshold
            self.measureTiming = measureTiming
        }
    }

    public convenience init(parameters: CodecParameters, format: VideoFormat?, threads: Int? = nil, handler: @escaping DecodeHandler) throws {
        try self.init(parameters: parameters, format: format, threads: threads, options: Options(), handler: handler)
    }

    static func validateRawFormat(_ parameters: CodecParameters) throws {
        let stream = parameters.pointer.pointee
        let source = AVPixelFormat(rawValue: stream.format)
        guard let desc = av_pix_fmt_desc_get(source)?.pointee else { return }
        let depth = Int(desc.comp.0.depth)
        guard nativeLayout(source, depth: depth, full: stream.color_range == AVCOL_RANGE_JPEG) != nil else {
            throw EngineError.unsupportedCodec("No native bi-planar Core Video layout for \(String(cString: desc.name))")
        }
    }

    /// Some decoders still signal full range with the legacy yuvj names. Those use the same
    /// planar bytes, but passing that label to swscale would compress the samples to TV range.
    static func packingSource(_ source: AVPixelFormat) -> AVPixelFormat {
        guard let desc = av_pix_fmt_desc_get(source)?.pointee, desc.nb_components == 3,
              desc.comp.0.depth == 8, desc.comp.1.plane == 1, desc.comp.2.plane == 2,
              desc.flags & UInt64(AV_PIX_FMT_FLAG_RGB) == 0 else { return source }
        switch (desc.log2_chroma_w, desc.log2_chroma_h) {
        case (1, 1): return AV_PIX_FMT_YUV420P
        case (1, 0): return AV_PIX_FMT_YUV422P
        case (0, 0): return AV_PIX_FMT_YUV444P
        default: return source
        }
    }

    /// Match plane geometry before asking swscale to interleave Cb and Cr. No chroma resampling.
    /// Core Video stores 10-bit samples in the high bits of each 16-bit word.
    static func nativeLayout(_ source: AVPixelFormat, depth: Int, full: Bool) -> (AVPixelFormat, OSType)? {
        guard let desc = av_pix_fmt_desc_get(source)?.pointee, desc.nb_components >= 3,
              desc.flags & UInt64(AV_PIX_FMT_FLAG_RGB) == 0 else { return nil }
        switch (desc.log2_chroma_w, desc.log2_chroma_h, depth) {
        case (1, 1, 8):
            return (AV_PIX_FMT_NV12, output420(depth, full))
        case (1, 1, 9...10):
            return (AV_PIX_FMT_P010LE, output420(depth, full))
        case (1, 0, 8):
            return (AV_PIX_FMT_NV16, full ? kCVPixelFormatType_422YpCbCr8BiPlanarFullRange : kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange)
        case (1, 0, 9...10):
            return (AV_PIX_FMT_P210LE, full ? kCVPixelFormatType_422YpCbCr10BiPlanarFullRange : kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
        case (0, 0, 8):
            return (AV_PIX_FMT_NV24, full ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange : kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
        case (0, 0, 9...10):
            return (AV_PIX_FMT_P410LE, full ? kCVPixelFormatType_444YpCbCr10BiPlanarFullRange : kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)
        case (1, 0, 11...16) where !full:
            return (AV_PIX_FMT_P216LE, kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange)
        case (0, 0, 11...16) where !full:
            return (AV_PIX_FMT_P416LE, kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange)
        default:
            return nil
        }
    }

    private static func output420(_ depth: Int, _ full: Bool) -> OSType {
        VTVideoDecoder.outputPixelFormat(bitDepth: depth, fullRange: full)
    }
}
