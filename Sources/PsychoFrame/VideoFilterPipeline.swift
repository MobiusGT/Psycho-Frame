import CReelDeps
import Foundation
import ReelCore
import ReelEngine

typealias FramePointer = UnsafeMutablePointer<AVFrame>

/// One owned FFmpeg reference. All native state stays on its batch cursor.
final class Picture {
    let frame: FramePointer

    init(copying source: FramePointer? = nil) throws {
        guard let frame = av_frame_alloc() else { throw EngineError.decoderFailed("Frame allocation") }
        self.frame = frame
        if let source { try FFmpegError.check(av_frame_ref(frame, source), "retain picture") }
    }

    deinit {
        var storage = Optional(frame)
        av_frame_free(&storage)
    }

    var format: AVPixelFormat { AVPixelFormat(rawValue: frame.pointee.format) }
    var name: String { av_get_pix_fmt_name(format).map { String(cString: $0) } ?? "unknown" }
    var depth: Int { Int(av_pix_fmt_desc_get(format)?.pointee.comp.0.depth ?? 0) }
    var isRGB: Bool {
        guard let desc = av_pix_fmt_desc_get(format)?.pointee else { return false }
        return desc.flags & UInt64(AV_PIX_FMT_FLAG_RGB) != 0
    }
    var isGray: Bool {
        guard let desc = av_pix_fmt_desc_get(format)?.pointee else { return false }
        return desc.flags & UInt64(AV_PIX_FMT_FLAG_RGB) == 0 && desc.nb_components == 1
    }
    var size: VideoSize { .init(width: Int(frame.pointee.width), height: Int(frame.pointee.height)) }
    var order: VideoFieldOrder {
        guard frame.pointee.flags & AV_FRAME_FLAG_INTERLACED != 0 else { return .progressive }
        return frame.pointee.flags & AV_FRAME_FLAG_TOP_FIELD_FIRST != 0 ? .topDisplayedFirst : .bottomDisplayedFirst
    }

    func setOrder(_ order: VideoFieldOrder) {
        if order == .unknown { return }
        frame.pointee.flags &= ~(AV_FRAME_FLAG_INTERLACED | AV_FRAME_FLAG_TOP_FIELD_FIRST)
        if order != .progressive { frame.pointee.flags |= AV_FRAME_FLAG_INTERLACED }
        if order == .topDisplayedFirst || order == .topCodedFirst { frame.pointee.flags |= AV_FRAME_FLAG_TOP_FIELD_FIRST }
    }

    func apply(_ tags: ColorMetadata) {
        if let value = tags.primaries, av_color_primaries_from_name(value) >= 0 {
            frame.pointee.color_primaries = AVColorPrimaries(rawValue: UInt32(av_color_primaries_from_name(value)))
        }
        if let value = tags.transferFunction, av_color_transfer_from_name(value) >= 0 {
            frame.pointee.color_trc = AVColorTransferCharacteristic(rawValue: UInt32(av_color_transfer_from_name(value)))
        }
        if let value = tags.yCbCrMatrix, av_color_space_from_name(value) >= 0 {
            frame.pointee.colorspace = AVColorSpace(rawValue: UInt32(av_color_space_from_name(value)))
        }
        if tags.range != .unspecified { frame.pointee.color_range = tags.range == .full ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG }
        if let value = tags.chromaLocation, av_chroma_location_from_name(value) >= 0 {
            frame.pointee.chroma_location = AVChromaLocation(rawValue: UInt32(av_chroma_location_from_name(value)))
        }
        setOrder(tags.fieldOrder)
    }

    // Match copied field rows after fieldmatch. Never retain full source frames for delayed output.
    func fieldHash(_ parity: Int) -> Int {
        var hash = Hasher()
        let bytes = size.width * (depth > 8 ? 2 : 1)
        guard let data = frame.pointee.data.0, abs(Int(frame.pointee.linesize.0)) >= bytes else { return 0 }
        for row in stride(from: parity, to: size.height, by: 2) {
            let line = data.advanced(by: row * Int(frame.pointee.linesize.0))
            hash.combine(bytes: UnsafeRawBufferPointer(start: line, count: bytes))
        }
        return hash.finalize()
    }

    func copy(identity: FrameIdentity, color: ColorMetadataProvenance, source: DecodedInfo) throws -> SoftwareVideoFrame {
        let invalid = FrameExtractionError.unsupportedFormat(name)
        let unsupportedFlags = UInt64(
            AV_PIX_FMT_FLAG_BE | AV_PIX_FMT_FLAG_BITSTREAM | AV_PIX_FMT_FLAG_PAL
                | AV_PIX_FMT_FLAG_HWACCEL | AV_PIX_FMT_FLAG_BAYER | AV_PIX_FMT_FLAG_XYZ
        )
        guard let desc = av_pix_fmt_desc_get(format)?.pointee, desc.flags & unsupportedFlags == 0,
              depth >= 8, depth <= 32,
              depth <= 16 || desc.flags & UInt64(AV_PIX_FMT_FLAG_FLOAT) != 0 else { throw invalid }
        let count = Int(av_pix_fmt_count_planes(format))
        let layout: ChromaSubsampling
        if desc.flags & UInt64(AV_PIX_FMT_FLAG_RGB) != 0 {
            layout = .rgb
        } else if desc.nb_components == 1 {
            layout = .gray
        } else {
            switch (desc.log2_chroma_w, desc.log2_chroma_h) {
            case (1, 1): layout = .yuv420
            case (1, 0): layout = .yuv422
            case (0, 0): layout = .yuv444
            default: throw invalid
            }
        }
        guard (1...3).contains(count) || (layout == .rgb && count == 4),
              layout == .rgb || desc.nb_components == 1 || count > 1 else { throw invalid }
        let data = frame.pointee.data
        let pitch = frame.pointee.linesize
        let planes = [data.0, data.1, data.2, data.3]
        let strides = [pitch.0, pitch.1, pitch.2, pitch.3]
        let comps = [desc.comp.0, desc.comp.1, desc.comp.2, desc.comp.3]
        let storageBits = depth <= 8 ? 8 : (depth <= 16 ? 16 : 32)
        let sampleBytes = storageBits / 8
        var buffer = Data()
        var descriptors = [SoftwarePlaneDescriptor]()

        if layout == .rgb && count > 1 {
            // Normalize FFmpeg planar RGB/RGBA (gbrp*/gbrap*: plane 0=G, 1=B, 2=R[, 3=A])
            // to canonical SoftwareVideoFrame plane order (R, G, B[, A]) using AVPixFmtDescriptor.comp.
            guard Int(desc.nb_components) == count else { throw invalid }
            let sourcePlanes = (0..<count).map { Int(comps[$0].plane) }
            guard Set(sourcePlanes).count == count,
                  sourcePlanes.allSatisfy({ (0..<count).contains($0) }),
                  (0..<count).allSatisfy({ Int(comps[$0].depth) == depth }) else { throw invalid }
            let bytes = size.width * sampleBytes
            for index in 0..<count {
                let sourcePlane = sourcePlanes[index]
                let stride = Int(strides[sourcePlane])
                guard let base = planes[sourcePlane], abs(stride) >= bytes else { throw invalid }
                descriptors.append(try .init(
                    width: size.width, height: size.height, bytesPerRow: bytes, bitDepth: storageBits,
                    validBitDepth: depth, bitAlignment: comps[index].shift > 0 ? .msb : .lsb,
                    byteOffset: buffer.count, components: 1
                ))
                for row in 0..<size.height { buffer.append(base.advanced(by: row * stride), count: bytes) }
            }
        } else if layout == .rgb && count == 1 {
            let components = Int(desc.nb_components)
            let pixelBytes = components * sampleBytes
            guard (3...4).contains(components),
                  (0..<components).allSatisfy({
                      Int(comps[$0].plane) == 0 && Int(comps[$0].depth) == depth
                          && Int(comps[$0].step) == pixelBytes && Int(comps[$0].offset) >= 0
                          && Int(comps[$0].offset) < pixelBytes && Int(comps[$0].offset) % sampleBytes == 0
                  }) else { throw invalid }
            let offsets = (0..<components).map { Int(comps[$0].offset) }
            guard Set(offsets).count == components else { throw invalid }
            let bytes = size.width * pixelBytes
            let stride = Int(strides[0])
            guard let base = planes[0], abs(stride) >= bytes else { throw invalid }
            descriptors.append(try .init(
                width: size.width, height: size.height, bytesPerRow: bytes, bitDepth: storageBits,
                validBitDepth: depth, bitAlignment: comps[0].shift > 0 ? .msb : .lsb,
                byteOffset: buffer.count, components: components
            ))
            let canonical = offsets == (0..<components).map { $0 * sampleBytes }
            if canonical {
                for row in 0..<size.height { buffer.append(base.advanced(by: row * stride), count: bytes) }
            } else {
                var reordered = Data(count: bytes)
                for row in 0..<size.height {
                    let srcRow = base.advanced(by: row * stride)
                    reordered.withUnsafeMutableBytes { dst in
                        guard let dstBase = dst.baseAddress else { return }
                        for col in 0..<size.width {
                            let srcPixel = srcRow.advanced(by: col * pixelBytes)
                            let dstPixel = dstBase.advanced(by: col * pixelBytes)
                            for channel in 0..<components {
                                memcpy(dstPixel.advanced(by: channel * sampleBytes),
                                       srcPixel.advanced(by: offsets[channel]),
                                       sampleBytes)
                            }
                        }
                    }
                    buffer.append(reordered)
                }
            }
        } else {
            for index in 0..<count {
                let width = index > 0 && desc.log2_chroma_w == 1 ? (size.width + 1) / 2 : size.width
                let height = index > 0 && desc.log2_chroma_h == 1 ? (size.height + 1) / 2 : size.height
                let components = count == 1 ? Int(desc.nb_components) : (count == 2 && index == 1 ? 2 : 1)
                let bytes = width * components * sampleBytes
                let stride = Int(strides[index])
                guard let base = planes[index], abs(stride) >= bytes else { throw invalid }
                descriptors.append(try .init(width: width, height: height, bytesPerRow: bytes, bitDepth: storageBits,
                                             validBitDepth: depth, bitAlignment: desc.comp.0.shift > 0 ? .msb : .lsb,
                                             byteOffset: buffer.count, components: components))
                for row in 0..<height { buffer.append(base.advanced(by: row * stride), count: bytes) }
            }
        }
        return try SoftwareVideoFrame(data: buffer, planes: descriptors, chromaSubsampling: layout, codedSize: size,
                                      identity: identity, colorProvenance: color, hdr10Plus: source.hdr, dolbyVision: source.dovi)
    }
}

final class VideoFilterPipeline {
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private let input: UnsafeMutablePointer<AVFilterContext>
    private let output: UnsafeMutablePointer<AVFilterContext>

    init(_ filters: String, picture: Picture, base: Rational, rate: Rational) throws {
        var storage = avfilter_graph_alloc()
        defer { avfilter_graph_free(&storage) }
        guard let graph = storage else { throw EngineError.decoderFailed("Filter allocation") }
        graph.pointee.nb_threads = 1
        avfilter_graph_set_auto_convert(graph, UInt32(truncatingIfNeeded: AVFILTER_AUTO_CONVERT_NONE))
        let size = picture.size
        let source = "buffer@input=video_size=\(size.width)x\(size.height):pix_fmt=\(picture.name)"
            + ":time_base=\(base.num)/\(base.den):pixel_aspect=1/1:frame_rate=\(rate.num)/\(rate.den)"
        var inputs: UnsafeMutablePointer<AVFilterInOut>?
        var outputs: UnsafeMutablePointer<AVFilterInOut>?
        defer {
            avfilter_inout_free(&inputs)
            avfilter_inout_free(&outputs)
        }
        try FFmpegError.check(avfilter_graph_parse2(graph, "\(source),\(filters),buffersink@output", &inputs, &outputs),
                              "parse \(filters)")
        guard inputs == nil, outputs == nil,
              let input = avfilter_graph_get_filter(graph, "buffer@input"),
              let output = avfilter_graph_get_filter(graph, "buffersink@output") else {
            throw FrameExtractionError.unavailable(filters)
        }
        // zscale negotiates its output from the link before seeing the first picture.
        guard let parameters = av_buffersrc_parameters_alloc() else { throw EngineError.decoderFailed("Buffer source") }
        defer { av_free(parameters) }
        parameters.pointee.color_space = picture.frame.pointee.colorspace
        parameters.pointee.color_range = picture.frame.pointee.color_range
        parameters.pointee.chroma_location = picture.frame.pointee.chroma_location
        try FFmpegError.check(av_buffersrc_parameters_set(input, parameters), "set source color")
        try FFmpegError.check(avfilter_graph_config(graph, nil), "configure \(filters)")
        self.input = input
        self.output = output
        self.graph = graph
        storage = nil
    }

    deinit { avfilter_graph_free(&graph) }

    var timebase: Rational {
        let base = av_buffersink_get_time_base(output)
        return Rational(base.num, base.den)
    }

    func submit(_ picture: Picture) throws {
        try FFmpegError.check(av_buffersrc_write_frame(input, picture.frame), "submit picture")
    }

    func finish(at pts: Int64) throws {
        try FFmpegError.check(av_buffersrc_close(input, pts, 0), "flush filter")
    }

    func receive() throws -> Picture? {
        let picture = try Picture()
        let result = av_buffersink_get_frame(output, picture.frame)
        if result == reel_averror_eagain() || result == reel_averror_eof() { return nil }
        try FFmpegError.check(result, "filter picture")
        return picture
    }
}

struct DecodedInfo {
    let identity: FrameIdentity
    let decode: ProcessingDecode
    let container: ColorMetadata
    let bitstream: ColorMetadata
    let sample: ColorMetadata
    let hdr: HDR10PlusMetadata?
    let dovi: DolbyVisionMetadata?
    let fields: [Int]

    init(_ picture: Picture, reader: OfflineVideoReader, identity: FrameIdentity, configuration: FrameExtractorConfiguration) {
        self.identity = identity
        let frame = picture.frame
        let context = reader.context.pointee
        let params: UnsafeMutablePointer<AVCodecParameters> = reader.stream.pointee.codecpar
        let grain = context.codec_id == AV_CODEC_ID_AV1 && configuration.av1FilmGrainPolicy != .bypass
            && av_frame_get_side_data(frame, AV_FRAME_DATA_FILM_GRAIN_PARAMS) != nil
        decode = ProcessingDecode(path: .offClockSoftware, pixelFormat: picture.name, bitDepth: picture.depth,
                                  av1FilmGrainApplied: grain)
        let side = av_packet_side_data_get(params.pointee.coded_side_data, params.pointee.nb_coded_side_data,
                                             AV_PKT_DATA_DOVI_CONF)
        let record = side.flatMap { side -> AVDOVIDecoderConfigurationRecord? in
            guard side.pointee.size >= MemoryLayout<AVDOVIDecoderConfigurationRecord>.size, let data = side.pointee.data else { return nil }
            return UnsafeRawPointer(data).loadUnaligned(as: AVDOVIDecoderConfigurationRecord.self)
        }
        let config = record.map {
            DolbyVisionConfig(profile: Int($0.dv_profile), level: Int($0.dv_level), rpu: $0.rpu_present_flag != 0,
                              el: $0.el_present_flag != 0, bl: $0.bl_present_flag != 0, compatibilityID: Int($0.dv_bl_signal_compatibility_id))
        }
        let tags = ColorMetadata(VideoColor(codecParameters: params), chroma: params.pointee.chroma_location,
                                 depth: reader.video.bitDepth, dolbyVision: config)
        let crop = MediaProber.pixelCrop(params.pointee)
        let rect = VideoCropRect(x: crop.left, y: crop.top, width: picture.size.width - crop.left - crop.right,
                                 height: picture.size.height - crop.top - crop.bottom)
        container = tags.geometry(aspect: reader.stream.pointee.sample_aspect_ratio,
                                  transform: .init(rotationDegrees: Double(reader.video.rotation)), crop: rect)
        let codec = VideoColor(primaries: context.color_primaries, transfer: context.color_trc,
                               matrix: context.colorspace, range: context.color_range)
        bitstream = ColorMetadata(codec, chroma: context.chroma_sample_location, depth: picture.depth)
            .geometry(aspect: context.sample_aspect_ratio)
        sample = ColorMetadata(VideoColor(frame: frame), chroma: frame.pointee.chroma_location, depth: picture.depth)
            .geometry(aspect: frame.pointee.sample_aspect_ratio, order: picture.order)
        hdr = HDR10PlusMetadata(frame: UnsafePointer(frame))
        if let data = av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_METADATA)?.pointee.data {
            var metadata = DolbyVisionMetadata(copying: UnsafeRawPointer(data).assumingMemoryBound(to: AVDOVIMetadata.self),
                                               configuration: record)
            metadata.stage = .baseLayerDecoded
            dovi = metadata
        } else {
            dovi = nil
        }
        if case .ivtc = configuration.transform { fields = [picture.fieldHash(0), picture.fieldHash(1)] }
        else { fields = [] }
    }

    func color(_ override: ColorOverride) -> ColorMetadataProvenance {
        .init(container: container, bitstream: bitstream, perFrame: sample, override: override.isEmpty ? nil : override)
    }
}

private extension ColorMetadata {
    func geometry(aspect: AVRational, order: VideoFieldOrder = .unknown, transform: DisplayTransform? = nil,
                  crop: VideoCropRect? = nil, depth: Int? = nil) -> Self {
        let ratio = aspect.num > 0 && aspect.den > 0 ? RationalSize(numerator: Int(aspect.num), denominator: Int(aspect.den)) : nil
        return Self(primaries: primaries, transferFunction: transferFunction, yCbCrMatrix: yCbCrMatrix,
                    range: range, chromaLocation: chromaLocation, bitDepth: depth ?? bitDepth,
                    masteringDisplay: masteringDisplay, contentLightLevel: contentLightLevel, dolbyVision: dolbyVision,
                    fieldOrder: order, sampleAspectRatio: ratio ?? sampleAspectRatio,
                    displayTransform: transform ?? displayTransform, containerCropRect: crop ?? containerCropRect)
    }
}

private extension ColorMetadataProvenance {
    init(source: Self, inputSize: VideoSize, picture: Picture, filtered: Bool, temporal: Bool) {
        let base = source.effective
        let crop = Self.scaledCropRect(base.containerCropRect, from: inputSize, to: picture.size)
        let fieldOrder = temporal ? picture.order : base.fieldOrder
        let refreshed: ColorMetadata
        if filtered {
            let outColor = VideoColor(frame: picture.frame)
            let outInfo = outColor.info
            let isRGB = picture.isRGB
            let range: ColorMetadata.Range
            if isRGB {
                // zscale always outputs full-range RGB (ZIMG_RANGE_FULL) with identity matrix.
                range = .full
            } else {
                switch outColor.range {
                case AVCOL_RANGE_JPEG: range = .full
                case AVCOL_RANGE_MPEG: range = .limited
                default: range = base.range
                }
            }
            let matrix = isRGB ? "rgb" : (outInfo.matrix ?? base.yCbCrMatrix)
            let chroma: String?
            if isRGB || picture.isGray {
                chroma = nil
            } else if picture.frame.pointee.chroma_location != AVCHROMA_LOC_UNSPECIFIED {
                chroma = av_chroma_location_name(picture.frame.pointee.chroma_location).map { String(cString: $0) }
            } else {
                chroma = base.chromaLocation
            }
            refreshed = ColorMetadata(
                primaries: outInfo.primaries ?? base.primaries,
                transferFunction: outInfo.transfer ?? base.transferFunction,
                yCbCrMatrix: matrix,
                range: range,
                chromaLocation: chroma,
                bitDepth: picture.depth,
                masteringDisplay: base.masteringDisplay,
                contentLightLevel: base.contentLightLevel,
                dolbyVision: base.dolbyVision,
                fieldOrder: fieldOrder,
                sampleAspectRatio: base.sampleAspectRatio,
                displayTransform: base.displayTransform,
                containerCropRect: crop
            )
        } else {
            refreshed = ColorMetadata(
                primaries: base.primaries,
                transferFunction: base.transferFunction,
                yCbCrMatrix: base.yCbCrMatrix,
                range: base.range,
                chromaLocation: base.chromaLocation,
                bitDepth: picture.depth,
                masteringDisplay: base.masteringDisplay,
                contentLightLevel: base.contentLightLevel,
                dolbyVision: base.dolbyVision,
                fieldOrder: fieldOrder,
                sampleAspectRatio: base.sampleAspectRatio,
                displayTransform: base.displayTransform,
                containerCropRect: crop
            )
        }
        self.init(container: source.container, bitstream: source.bitstream, perFrame: source.perFrame,
                  override: source.override, effective: refreshed)
    }

    private static func scaledCropRect(_ crop: VideoCropRect?, from inputSize: VideoSize, to outputSize: VideoSize) -> VideoCropRect? {
        guard let crop, outputSize.width > 0, outputSize.height > 0 else { return crop }
        if inputSize == outputSize,
           crop.x >= 0, crop.y >= 0, crop.width > 0, crop.height > 0,
           crop.x <= outputSize.width - crop.width, crop.y <= outputSize.height - crop.height {
            return crop
        }
        guard inputSize.width > 0, inputSize.height > 0 else {
            return VideoCropRect(x: 0, y: 0, width: outputSize.width, height: outputSize.height)
        }
        if crop.x == 0, crop.y == 0, crop.width == inputSize.width, crop.height == inputSize.height {
            return VideoCropRect(x: 0, y: 0, width: outputSize.width, height: outputSize.height)
        }
        let scaleX = Double(outputSize.width) / Double(inputSize.width)
        let scaleY = Double(outputSize.height) / Double(inputSize.height)
        let x0 = min(max(0, Int((Double(crop.x) * scaleX).rounded())), outputSize.width - 1)
        let y0 = min(max(0, Int((Double(crop.y) * scaleY).rounded())), outputSize.height - 1)
        let x1 = min(max(x0 + 1, Int((Double(crop.x + crop.width) * scaleX).rounded())), outputSize.width)
        let y1 = min(max(y0 + 1, Int((Double(crop.y + crop.height) * scaleY).rounded())), outputSize.height)
        return VideoCropRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}

struct OutputPicture {
    let picture: Picture
    let info: DecodedInfo
    let ordinal: Int
    let pts: RationalTime
    let end: RationalTime
    let contributors: [ContributingFrameReference]

    func identity(for transform: SourceTransform, request: UUID? = nil) throws -> FrameIdentity {
        let source = info.identity.output(ordinal: nil, interval: nil, contributors: [], request: request)
        if case .assumeFPS = transform { return try transform.retime(source, ordinal: ordinal) }
        if transform == .none { return source }
        return source.output(ordinal: ordinal, interval: pts...max(end, pts), contributors: contributors)
    }

    func result(_ request: FrameExtractionRequest, configuration: FrameExtractorConfiguration,
                scaler: PictureScaler) throws -> ExtractedFrameResult {
        let transform = configuration.transform
        let id = try identity(for: transform, request: request.requestID)
        let tags = info.color(request.colorOverride ?? configuration.defaultColorOverride)
        let options = request.output
        let output = try scaler.convert(picture, options: options, tags: tags.effective, temporal: transform.temporal)
        let color = ColorMetadataProvenance(source: tags, inputSize: picture.size, picture: output,
                                            filtered: options != nil, temporal: transform.temporal)
        let frame = try output.copy(identity: id, color: color, source: info)
        let siting = color.effective.chromaSiting == .unspecified ? tags.effective.chromaSiting : color.effective.chromaSiting
        let steps = ProcessingSteps(resize: options?.size, resizeKernel: options?.kernel.rawValue,
                                    chromaReconstruction: options.map { "zscale \(siting.rawValue) \($0.dither.rawValue)" },
                                    temporalTransform: try transform.filters(depth: info.decode.bitDepth))
        let provenance = ProcessingProvenance(
            source: .init(streamID: String(id.streamIndex), fingerprint: id.sourceID.uuidString, identity: id),
            decode: info.decode, color: color, processing: steps,
            precision: .init(intermediateFormat: picture.name, outputFormat: output.name),
            environment: .init(renderer: "libavcodec/libavfilter"),
            result: .init(measurementDomain: frame.chromaSubsampling == .rgb ? .normalizedRGB : .rawYCbCr))
        return ExtractedFrameResult(requestID: request.requestID, frame: frame, provenance: provenance)
    }
}

final class PictureScaler {
    private var lastKey = ""
    private var pipeline: VideoFilterPipeline?

    func convert(_ input: Picture, options: ZScaleOutputOptions?, tags: ColorMetadata, temporal: Bool) throws -> Picture {
        guard let options else { return input }
        let size = options.size ?? input.size
        let format = options.pixelFormat ?? input.name
        guard (1...32768).contains(size.width), (1...32768).contains(size.height),
              size.width * size.height <= 134_217_728 else { throw TimelineError.invalidArgument }
        guard let name = av_get_pix_fmt_name(av_get_pix_fmt(format)), String(cString: name) == format else {
            throw FrameExtractionError.unsupportedFormat(format)
        }
        let source = try Picture(copying: input.frame)
        source.apply(tags)
        if temporal { source.setOrder(input.order) }
        let chroma = source.frame.pointee.chroma_location.rawValue
        let siting = chroma == 0 ? "" : ":chromalin=\(chroma - 1):chromal=\(chroma - 1)"
        let filters = "zscale=w=\(size.width):h=\(size.height):filter=\(options.kernel.rawValue)"
            + ":dither=\(options.dither.rawValue)\(siting),format=\(format)"
        let key = "\(input.size)\(input.name)\(filters)\(tags.primaries ?? "")\(tags.transferFunction ?? "")"
            + "\(tags.yCbCrMatrix ?? "")\(tags.range)\(source.order)"
        if key != lastKey {
            pipeline = try VideoFilterPipeline(filters, picture: source, base: Rational(1, 1), rate: Rational(1, 1))
            lastKey = key
        }
        try pipeline?.submit(source)
        guard let picture = try pipeline?.receive() else { throw EngineError.decoderFailed("zscale returned no picture") }
        return picture
    }
}

final class TemporalSequence {
    private let transform: SourceTransform
    private let base: Rational
    private let rate: Rational
    private var pipeline: VideoFilterPipeline?
    private var evidence = [Int: DecodedInfo]()
    private var lastEnd: Int64 = 0
    private var ordinal = 0
    private var lastSource = -1

    init(transform: SourceTransform, base: Rational, rate: Rational) {
        self.transform = transform
        self.base = base
        self.rate = rate
    }

    func push(_ picture: Picture, info: DecodedInfo, index: Int, duration: Int64) throws {
        if pipeline == nil {
            guard rate.num > 0, rate.den > 0, let filters = try transform.filters(depth: picture.depth) else {
                throw TimelineError.invalidArgument
            }
            pipeline = try VideoFilterPipeline(filters, picture: picture, base: base, rate: rate)
        }
        if case .ivtc(let config) = transform, config.method == .pullup, config.parity != .auto {
            picture.setOrder(config.parity == .tff ? .topDisplayedFirst : .bottomDisplayedFirst)
        }
        // The filters copy frame properties even when they rewrite PTS or duplicate a picture.
        try FFmpegError.check(av_dict_set(&picture.frame.pointee.metadata, "pf.index", String(index), 0), "mark source")
        picture.frame.pointee.pts = info.identity.normalizedTimelinePTS.normalizedPTS
        picture.frame.pointee.duration = duration
        lastEnd = picture.frame.pointee.pts + duration
        evidence[index] = info
        try pipeline?.submit(picture)
    }

    func finish() throws { try pipeline?.finish(at: lastEnd) }

    func next() throws -> OutputPicture? {
        guard let pipeline, let picture = try pipeline.receive() else { return nil }
        let frame = picture.frame.pointee
        guard let mark = av_dict_get(frame.metadata, "pf.index", nil, 0),
              let index = Int(String(cString: mark.pointee.value)), let info = evidence[index] else {
            throw EngineError.decoderFailed("Missing filter source identity")
        }
        guard picture.depth >= info.decode.bitDepth else { throw FrameExtractionError.unsupportedFormat(picture.name) }
        let contributors = references(index, picture: picture, info: info)
        lastSource = index
        evidence = evidence.filter { $0.key >= index - 2 }
        let timebase = pipeline.timebase
        let start = RationalTime(rawPTS: frame.pts, timebase: timebase)
        let end = RationalTime(rawPTS: frame.pts + max(1, frame.duration), timebase: timebase)
        defer { ordinal += 1 }
        return OutputPicture(picture: picture, info: info, ordinal: ordinal, pts: start, end: end, contributors: contributors)
    }

    private func references(_ index: Int, picture: Picture, info: DecodedInfo) -> [ContributingFrameReference] {
        func reference(_ index: Int, _ field: SourceField) -> ContributingFrameReference {
            .init(sourceOrdinal: index, field: field, bdmvSegmentOccurrence: evidence[index]?.identity.bdmvSegmentOccurrence)
        }
        if case .deinterlace(let config) = transform {
            if config.deint == .interlaced && info.sample.fieldOrder == .progressive { return [reference(index, .frame)] }
            let firstTop = config.parity == .tff || (config.parity == .auto && info.sample.fieldOrder != .bottomDisplayedFirst)
            let top = (lastSource == index) != firstTop
            return [reference(index, top ? .top : .bottom)]
        }
        return (0...1).map { parity in
            let hash = picture.fieldHash(parity)
            let match = [index, index - 1, index + 1, index - 2, index + 2].first { evidence[$0]?.fields[parity] == hash }
            return reference(match ?? index, parity == 0 ? .top : .bottom)
        }
    }
}
