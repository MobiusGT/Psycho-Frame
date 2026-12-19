import CReelDeps
import Foundation
import Testing
@testable import PsychoFrame

struct ColorAndDolbyVisionTests {
    @Test func legacyAndResolvedColor() {
        let old = ColorMetadata(primaries: "bt709", transferFunction: "bt709", yCbCrMatrix: "bt709",
                                range: .limited, chromaLocation: "left", bitDepth: 10)
        let legacy = ColorOverride(primaries: .bt2020, transfer: .pq, matrix: .bt2020, range: .full)
        #expect(old.applying(legacy).isPQ)
        #expect(old.fieldOrder == .unknown && old.chromaSiting == .left)
        let crop = VideoCropRect(x: 2, y: 4, width: 720, height: 480)
        let stream = ColorMetadata(primaries: "bt2020", bitDepth: 10, fieldOrder: .topCodedFirst,
                                   sampleAspectRatio: .init(numerator: 8, denominator: 9),
                                   displayTransform: .init(rotationDegrees: 90, flipVertical: true), containerCropRect: crop)
        let frame = ColorMetadata(transferFunction: "arib-std-b67", bitDepth: 10)
        let edits = ColorOverride(chromaLocation: .topLeft, fieldOrder: .bottomDisplayedFirst)
        let history = ColorMetadataProvenance(container: old, bitstream: stream, perFrame: frame, override: edits)
        let color = history.effective
        #expect(history.container == old && history.perFrame == frame && history.override == edits)
        #expect(color.primaries == "bt2020" && color.isHLG && color.isHDR && !color.isPQ)
        #expect(color.range == .limited && color.yCbCrMatrix == "bt709")
        #expect(color.chromaSiting == .topLeft && color.fieldOrder == .bottomDisplayedFirst)
        #expect(color.containerCropRect == crop && color.displayTransform?.flipVertical == true)
        #expect(color.sampleAspectRatio?.denominator == 9)
        #expect(PsychoFrameConfiguration.default.av1FilmGrainPolicy == .default)
        #expect(PsychoFrameConfiguration(av1FilmGrainPolicy: .bypass).av1FilmGrainPolicy == .bypass)
    }

    @Test func profile5IPTPQc2AndExtensions() throws {
        let data = try #require(av_dovi_metadata_alloc(nil))
        defer { av_free(data) }
        var config = AVDOVIDecoderConfigurationRecord()
        config.dv_profile = 5
        av_dovi_get_header(data).pointee.bl_video_full_range_flag = 1
        av_dovi_get_header(data).pointee.bl_bit_depth = 10
        av_dovi_get_color(data).pointee.ycc_to_rgb_matrix.8 = AVRational(num: -13, den: 8192)
        av_dovi_get_color(data).pointee.signal_color_space = 2
        av_dovi_get_color(data).pointee.source_max_pq = 3079
        data.pointee.num_ext_blocks = 2
        av_dovi_get_ext(data, 0).pointee.level = 1
        av_dovi_get_ext(data, 0).pointee.l1.avg_pq = 1024
        av_dovi_get_ext(data, 1).pointee.level = 5
        av_dovi_get_ext(data, 1).pointee.l5.top_offset = 132
        let copy = DolbyVisionMetadata(copying: data, configuration: config)
        av_dovi_get_color(data).pointee.source_max_pq = 0
        #expect(copy.header.dvProfile == 5 && copy.header.blVideoFullRangeFlag)
        #expect(copy.header.blBitDepth == 10 && copy.color.signalColorSpace == 2)
        #expect(copy.color.sourceMaxPq == 3079 && copy.color.yccToRgbMatrix.last == Rational(-13, 8192))
        #expect(copy.level1?.avgPq == 1024 && copy.level5?.topOffset == 132)
        #expect(copy.stage == .metadataDetected)
        #expect(try JSONDecoder().decode(DolbyVisionMetadata.self, from: JSONEncoder().encode(copy)) == copy)
    }

    @Test func profile7ResidualsAndCurves() throws {
        let data = try #require(av_dovi_metadata_alloc(nil))
        defer { av_free(data) }
        var config = AVDOVIDecoderConfigurationRecord()
        config.dv_profile = 7
        config.el_present_flag = 1
        let mapping = try #require(av_dovi_get_mapping(data))
        mapping.pointee.nlq_method_idc = AV_DOVI_NLQ_LINEAR_DZ
        mapping.pointee.nlq.2.nlq_offset = 511
        mapping.pointee.nlq.2.vdr_in_max = 4095
        mapping.pointee.nlq.2.linear_deadzone_slope = 17
        mapping.pointee.nlq.2.linear_deadzone_threshold = 9
        mapping.pointee.curves.1.num_pivots = 3
        mapping.pointee.curves.1.pivots.1 = 512
        mapping.pointee.curves.1.pivots.2 = 1023
        mapping.pointee.curves.1.poly_coef.0.2 = -27
        mapping.pointee.curves.1.mapping_idc.1 = AV_DOVI_MAPPING_MMR
        mapping.pointee.curves.1.mmr_coef.1.2.6 = -713
        av_dovi_get_header(data).pointee.disable_residual_flag = 0
        let fel = DolbyVisionMetadata(copying: data, configuration: config)
        av_dovi_get_header(data).pointee.disable_residual_flag = 1
        let mel = DolbyVisionMetadata(copying: data, configuration: config)
        #expect(!fel.header.disableResidualFlag && mel.header.disableResidualFlag)
        #expect(fel.header.dvProfile == 7 && fel.header.enhancementLayerPresent == true)
        #expect(fel.mapping.nlqMethodIDC == 0)
        let nlq = fel.mapping.nlq[2]
        #expect(nlq.nlqOffset == 511 && nlq.vdrInMax == 4095)
        #expect(nlq.linearDeadzoneSlope == 17 && nlq.linearDeadzoneThreshold == 9)
        let curve = fel.mapping.curves[1]
        #expect(curve.pivots == [0, 512, 1023] && curve.mappingIDC == [0, 1])
        #expect(curve.polynomialCoefficients[0][2] == -27 && curve.mmrCoefficients[1][2][6] == -713)
    }

    @Test func profile8Compatibility() throws {
        let data = try #require(av_dovi_metadata_alloc(nil))
        defer { av_free(data) }
        var config = AVDOVIDecoderConfigurationRecord()
        config.dv_profile = 8
        config.dv_bl_signal_compatibility_id = 1
        let hdr = DolbyVisionMetadata(copying: data, configuration: config)
        config.dv_bl_signal_compatibility_id = 4
        let hlg = DolbyVisionMetadata(copying: data, configuration: config)
        #expect(hdr.header.dvProfile == 8 && hdr.header.dvBLSignalCompatibilityID == 1)
        #expect(hlg.header.dvProfile == 8 && hlg.header.dvBLSignalCompatibilityID == 4)
        #expect(DolbyVisionMetadata(copying: data).header.dvProfile == nil)
    }

    @Test func dynamicHDRSideData() throws {
        var frame = av_frame_alloc()
        defer { av_frame_free(&frame) }
        let pointer = try #require(frame)
        #expect(HDR10PlusMetadata(frame: pointer) == nil)
        let hdr = try #require(av_dynamic_hdr_plus_create_side_data(pointer))
        hdr.pointee.num_windows = 1
        hdr.pointee.application_version = 1
        hdr.pointee.targeted_system_display_maximum_luminance = AVRational(num: 1000, den: 1)
        hdr.pointee.params.0.maxscl.2 = AVRational(num: 21, den: 100)
        hdr.pointee.params.0.tone_mapping_flag = 1
        hdr.pointee.params.0.num_bezier_curve_anchors = 1
        hdr.pointee.params.0.bezier_curve_anchors.0 = AVRational(num: 127, den: 1023)
        let copy = try #require(HDR10PlusMetadata(frame: pointer))
        av_frame_unref(pointer)
        #expect(copy.applicationVersion == 1 && copy.targetedSystemDisplayMaximumLuminance == Rational(1000, 1))
        #expect(copy.windows.first?.maxSCL.last == Rational(21, 100))
        #expect(copy.windows.first?.anchors == [Rational(127, 1023)])
    }

    @Test func stillStorage() throws {
        let size = VideoSize(width: 2, height: 2)
        let data = Data(repeating: 123, count: 28)
        let input = try HostPixelBufferInput(size: size, storage: .rgb16, data: data, bytesPerRow: 16,
                                            orientation: .right, color: .init(), linearLuminanceScale: .sdrReferenceWhite())
        #expect(input.data == data && input.orientation.rawValue == 6)
        #expect(input.linearLuminanceScale == .sdrReferenceWhite(nits: 203))
        #expect(throws: PixelBufferError.invalidStride) {
            try HostPixelBufferInput.validate(size: size, storage: .rgba32Float, bytesPerRow: 31, byteCount: 64)
        }
        #expect(throws: PixelBufferError.insufficientStorage) {
            try HostPixelBufferInput.validate(size: size, storage: .rgb16, bytesPerRow: 16, byteCount: 27)
        }
        #expect(throws: PixelBufferError.invalidDimensions) {
            try HostPixelBufferInput.validate(size: .init(width: 0, height: 1), storage: .rgb8, bytesPerRow: 0, byteCount: 0)
        }
        #expect(throws: PixelBufferError.invalidStride) {
            try HostPixelBufferInput.validate(size: .init(width: .max, height: 2), storage: .rgba16, bytesPerRow: .max, byteCount: 0)
        }
    }
}
