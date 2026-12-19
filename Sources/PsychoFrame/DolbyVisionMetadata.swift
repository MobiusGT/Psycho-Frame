import CReelDeps

/// Evidence of Dolby Vision processing. Detection alone implies no composition.
public enum DolbyVisionProcessingStage: String, Sendable, Hashable, Codable {
    /// An RPU metadata block was found.
    case metadataDetected
    /// Base layer samples were decoded.
    case baseLayerDecoded
    /// RPU reshaping was applied to samples.
    case rpuReshapingApplied
    /// An enhancement layer was found.
    case enhancementLayerPresent
    /// Enhancement and base pictures were matched.
    case enhancementLayerSynced
    /// Full enhancement layer residuals were composed.
    case fullFELCompositionApplied
}

/// RPU syntax and optional stream configuration, kept distinct from processing state.
public struct DolbyVisionRPUHeader: Sendable, Hashable, Codable {
    /// RPU type code.
    public let rpuType: UInt8
    /// RPU format code.
    public let rpuFormat: UInt16
    /// VDR profile in the RPU.
    public let vdrRpuProfile: UInt8
    /// VDR level in the RPU.
    public let vdrRpuLevel: UInt8
    /// Explicit chroma resampling filter flag.
    public let chromaResamplingExplicitFilterFlag: Bool
    /// Signaled coefficient representation.
    public let coefDataType: UInt8
    /// Binary denominator exponent of fixed-point coefficients.
    public let coefLog2Denom: UInt8
    /// RPU normalization indicator.
    public let vdrRpuNormalizedIDC: UInt8
    /// Whether the base layer uses full range.
    public let blVideoFullRangeFlag: Bool
    /// Base layer bit depth.
    public let blBitDepth: UInt8
    /// Enhancement layer bit depth.
    public let elBitDepth: UInt8
    /// VDR working bit depth.
    public let vdrBitDepth: UInt8
    /// Spatial resampling filter flag.
    public let spatialResamplingFilterFlag: Bool
    /// Enhancement layer resampling flag.
    public let elSpatialResamplingFilterFlag: Bool
    /// Residual disabled, as in a Profile 7 minimum enhancement layer.
    public let disableResidualFlag: Bool
    /// Extended base layer inverse mapping indicator.
    public let extMappingIDC0To4: UInt8
    /// Reserved upper mapping bits.
    public let extMappingIDC5To7: UInt8
    /// Decoder profile, including Profile 5 IPTPQc2.
    public let dvProfile: UInt8?
    /// Base compatibility identifier, including 1 for HDR10 and 4 for HLG.
    public let dvBLSignalCompatibilityID: UInt8?
    /// Enhancement layer advertised by the configuration record.
    public let enhancementLayerPresent: Bool?

    init(_ value: AVDOVIRpuDataHeader, configuration: AVDOVIDecoderConfigurationRecord?) {
        rpuType = value.rpu_type
        rpuFormat = value.rpu_format
        vdrRpuProfile = value.vdr_rpu_profile
        vdrRpuLevel = value.vdr_rpu_level
        chromaResamplingExplicitFilterFlag = value.chroma_resampling_explicit_filter_flag != 0
        coefDataType = value.coef_data_type
        coefLog2Denom = value.coef_log2_denom
        vdrRpuNormalizedIDC = value.vdr_rpu_normalized_idc
        blVideoFullRangeFlag = value.bl_video_full_range_flag != 0
        blBitDepth = value.bl_bit_depth
        elBitDepth = value.el_bit_depth
        vdrBitDepth = value.vdr_bit_depth
        spatialResamplingFilterFlag = value.spatial_resampling_filter_flag != 0
        elSpatialResamplingFilterFlag = value.el_spatial_resampling_filter_flag != 0
        disableResidualFlag = value.disable_residual_flag != 0
        extMappingIDC0To4 = value.ext_mapping_idc_0_4
        extMappingIDC5To7 = value.ext_mapping_idc_5_7
        dvProfile = configuration?.dv_profile
        dvBLSignalCompatibilityID = configuration?.dv_bl_signal_compatibility_id
        enhancementLayerPresent = configuration.map { $0.el_present_flag != 0 }
    }
}

/// Display management color transforms with exact row-major coefficients.
public struct DolbyVisionColorMetadata: Sendable, Hashable, Codable {
    /// Display management metadata identifier.
    public let dmMetadataID: UInt8
    /// Scene refresh indicator.
    public let sceneRefreshFlag: Bool
    /// Three by three matrix applied before PQ linearization.
    public let yccToRgbMatrix: [Rational]
    /// Three neutral input offsets.
    public let yccToRgbOffset: [Rational]
    /// Three by three matrix applied after linearization.
    public let rgbToLmsMatrix: [Rational]
    /// Signal EOTF code.
    public let signalEotf: UInt16
    /// First EOTF parameter.
    public let signalEotfParam0: UInt16
    /// Second EOTF parameter.
    public let signalEotfParam1: UInt16
    /// Third EOTF parameter.
    public let signalEotfParam2: UInt32
    /// Signal bit depth.
    public let signalBitDepth: UInt8
    /// Signal color space code.
    public let signalColorSpace: UInt8
    /// Signal chroma format code.
    public let signalChromaFormat: UInt8
    /// Two-bit range indicator.
    public let signalFullRangeFlag: UInt8
    /// Minimum source PQ code.
    public let sourceMinPq: UInt16
    /// Maximum source PQ code.
    public let sourceMaxPq: UInt16
    /// Source display diagonal.
    public let sourceDiagonal: UInt16

    init(_ value: AVDOVIColorMetadata) {
        dmMetadataID = value.dm_metadata_id
        sceneRefreshFlag = value.scene_refresh_flag != 0
        yccToRgbMatrix = rationals(value.ycc_to_rgb_matrix)
        yccToRgbOffset = rationals(value.ycc_to_rgb_offset)
        rgbToLmsMatrix = rationals(value.rgb_to_lms_matrix)
        signalEotf = value.signal_eotf
        signalEotfParam0 = value.signal_eotf_param0
        signalEotfParam1 = value.signal_eotf_param1
        signalEotfParam2 = value.signal_eotf_param2
        signalBitDepth = value.signal_bit_depth
        signalColorSpace = value.signal_color_space
        signalChromaFormat = value.signal_chroma_format
        signalFullRangeFlag = value.signal_full_range_flag
        sourceMinPq = value.source_min_pq
        sourceMaxPq = value.source_max_pq
        sourceDiagonal = value.source_diagonal
    }
}

/// Nonlinear quantization parameters for one component.
public struct DolbyVisionNLQParameters: Sendable, Hashable, Codable {
    /// Component offset.
    public let nlqOffset: UInt16
    /// Maximum input value.
    public let vdrInMax: UInt64
    /// Linear deadzone slope.
    public let linearDeadzoneSlope: UInt64
    /// Linear deadzone threshold.
    public let linearDeadzoneThreshold: UInt64

    init(_ value: AVDOVINLQParams) {
        nlqOffset = value.nlq_offset
        vdrInMax = value.vdr_in_max
        linearDeadzoneSlope = value.linear_deadzone_slope
        linearDeadzoneThreshold = value.linear_deadzone_threshold
    }
}

/// Piecewise reshaping data for a single component, indexed by pivot interval.
public struct DolbyVisionReshapingCurve: Sendable, Hashable, Codable {
    /// Ascending pivot codes.
    public let pivots: [UInt16]
    /// Per-piece method, zero for polynomial and one for MMR.
    public let mappingIDC: [UInt32]
    /// Polynomial degree for each piece.
    public let polynomialOrder: [UInt8]
    /// Three coefficients per piece in ascending power order.
    public let polynomialCoefficients: [[Int64]]
    /// Multiple linear regression order per piece.
    public let mmrOrder: [UInt8]
    /// Constant term for each regression.
    public let mmrConstant: [Int64]
    /// Regression coefficients indexed by piece, order and term.
    public let mmrCoefficients: [[[Int64]]]

    init(_ value: AVDOVIReshapingCurve) {
        pivots = Array(elements(value.pivots, UInt16.self).prefix(Int(value.num_pivots)))
        let pieces = max(0, pivots.count - 1)
        mappingIDC = elements(value.mapping_idc, AVDOVIMappingMethod.self).prefix(pieces).map(\.rawValue)
        polynomialOrder = Array(elements(value.poly_order, UInt8.self).prefix(pieces))
        mmrOrder = Array(elements(value.mmr_order, UInt8.self).prefix(pieces))
        mmrConstant = Array(elements(value.mmr_constant, Int64.self).prefix(pieces))
        let polynomial = elements(value.poly_coef, Int64.self)
        let mmr = elements(value.mmr_coef, Int64.self)
        polynomialCoefficients = (0..<pieces).map { Array(polynomial[($0 * 3)...].prefix(3)) }
        mmrCoefficients = (0..<pieces).map { piece in
            (0..<3).map { order in
                let start = (piece * 3 + order) * 7
                return Array(mmr[start...].prefix(7))
            }
        }
    }
}

/// Three-component base reshaping and enhancement quantization metadata.
public struct DolbyVisionDataMapping: Sendable, Hashable, Codable {
    /// Mapping RPU identifier.
    public let vdrRpuID: UInt8
    /// Mapping color space code.
    public let mappingColorSpace: UInt8
    /// Chroma format indicator.
    public let mappingChromaFormatIDC: UInt8
    /// Reshaping curves in component order.
    public let curves: [DolbyVisionReshapingCurve]
    /// NLQ method, negative one for no quantization.
    public let nlqMethodIDC: Int32
    /// Horizontal partition count.
    public let numXPartitions: UInt32
    /// Vertical partition count.
    public let numYPartitions: UInt32
    /// Quantization parameters in component order.
    public let nlq: [DolbyVisionNLQParameters]
    /// NLQ pivot codes.
    public let nlqPivots: [UInt16]

    init(_ value: AVDOVIDataMapping) {
        vdrRpuID = value.vdr_rpu_id
        mappingColorSpace = value.mapping_color_space
        mappingChromaFormatIDC = value.mapping_chroma_format_idc
        curves = elements(value.curves, AVDOVIReshapingCurve.self).map(DolbyVisionReshapingCurve.init)
        nlqMethodIDC = value.nlq_method_idc.rawValue
        numXPartitions = value.num_x_partitions
        numYPartitions = value.num_y_partitions
        nlq = elements(value.nlq, AVDOVINLQParams.self).map(DolbyVisionNLQParameters.init)
        nlqPivots = elements(value.nlq_pivots, UInt16.self)
    }
}

/// Level 1 dynamic PQ statistics.
public struct DolbyVisionLevel1Metadata: Sendable, Hashable, Codable {
    /// Minimum PQ code.
    public let minPq: UInt16
    /// Maximum PQ code.
    public let maxPq: UInt16
    /// Average PQ code.
    public let avgPq: UInt16

    init(_ value: AVDOVIDmLevel1) {
        minPq = value.min_pq
        maxPq = value.max_pq
        avgPq = value.avg_pq
    }
}

/// Level 5 active image offsets in pixels.
public struct DolbyVisionLevel5Metadata: Sendable, Hashable, Codable {
    /// Left inset.
    public let leftOffset: UInt16
    /// Right inset.
    public let rightOffset: UInt16
    /// Top inset.
    public let topOffset: UInt16
    /// Bottom inset.
    public let bottomOffset: UInt16

    init(_ value: AVDOVIDmLevel5) {
        leftOffset = value.left_offset
        rightOffset = value.right_offset
        topOffset = value.top_offset
        bottomOffset = value.bottom_offset
    }
}

/// Owned RPU snapshot, independent of FFmpeg side-data lifetime.
public struct DolbyVisionMetadata: Sendable, Hashable, Codable {
    /// RPU header and decoder configuration.
    public let header: DolbyVisionRPUHeader
    /// Reshaping curves and NLQ data.
    public let mapping: DolbyVisionDataMapping
    /// Signal transforms and source display characteristics.
    public let color: DolbyVisionColorMetadata
    /// PQ statistics when present.
    public let level1: DolbyVisionLevel1Metadata?
    /// Active area when present.
    public let level5: DolbyVisionLevel5Metadata?
    /// Processing confirmed by the producer.
    public var stage: DolbyVisionProcessingStage

    // The input is a live, FFmpeg-allocated metadata object with offset-based substructures.
    init(copying data: UnsafePointer<AVDOVIMetadata>, configuration: AVDOVIDecoderConfigurationRecord? = nil) {
        header = DolbyVisionRPUHeader(av_dovi_get_header(data).pointee, configuration: configuration)
        mapping = DolbyVisionDataMapping(av_dovi_get_mapping(data).pointee)
        color = DolbyVisionColorMetadata(av_dovi_get_color(data).pointee)
        level1 = av_dovi_find_level(data, 1).map { DolbyVisionLevel1Metadata($0.pointee.l1) }
        level5 = av_dovi_find_level(data, 5).map { DolbyVisionLevel5Metadata($0.pointee.l5) }
        stage = .metadataDetected
    }
}

// Imported fixed-size C arrays are homogeneous tuples. Copy by stride without escaping a pointer.
private func elements<Tuple, Element: BitwiseCopyable>(_ tuple: Tuple, _ type: Element.Type) -> [Element] {
    withUnsafeBytes(of: tuple) { bytes in
        let stride = MemoryLayout<Element>.stride
        return (0..<(bytes.count / stride)).map { bytes.loadUnaligned(fromByteOffset: $0 * stride, as: type) }
    }
}

private func rationals<Tuple>(_ tuple: Tuple) -> [Rational] {
    elements(tuple, AVRational.self).map { Rational($0.num, $0.den) }
}

/// An owned SMPTE ST 2094-40 metadata snapshot.
public struct HDR10PlusMetadata: Sendable, Hashable, Codable {
    /// Country code of the registered T.35 payload.
    public let countryCode: UInt8
    /// HDR10+ application version.
    public let applicationVersion: UInt8
    /// Peak luminance of the targeted system display.
    public let targetedSystemDisplayMaximumLuminance: Rational
    /// Per-window dynamic color transforms.
    public let windows: [HDR10PlusWindow]
    /// Target display peak grid in row order, empty when absent.
    public let targetPeakGrid: [[Rational]]
    /// Mastering display peak grid in row order, empty when absent.
    public let masteringPeakGrid: [[Rational]]

    init?(frame: UnsafePointer<AVFrame>) {
        guard let side = av_frame_get_side_data(frame, AV_FRAME_DATA_DYNAMIC_HDR_PLUS),
              side.pointee.size >= MemoryLayout<AVDynamicHDRPlus>.size, let data = side.pointee.data else { return nil }
        self.init(copying: UnsafeRawPointer(data).loadUnaligned(as: AVDynamicHDRPlus.self))
    }

    init(copying value: AVDynamicHDRPlus) {
        countryCode = value.itu_t_t35_country_code
        applicationVersion = value.application_version
        let peak = value.targeted_system_display_maximum_luminance
        targetedSystemDisplayMaximumLuminance = Rational(peak.num, peak.den)
        windows = elements(value.params, AVHDRPlusColorTransformParams.self)
            .prefix(Int(value.num_windows)).map(HDR10PlusWindow.init)
        func grid<T>(_ data: T, rows: UInt8, columns: UInt8) -> [[Rational]] {
            let values = rationals(data)
            return (0..<min(25, Int(rows))).map { Array(values[($0 * 25)...].prefix(min(25, Int(columns)))) }
        }
        targetPeakGrid = value.targeted_system_display_actual_peak_luminance_flag == 0 ? [] : grid(
            value.targeted_system_display_actual_peak_luminance,
            rows: value.num_rows_targeted_system_display_actual_peak_luminance,
            columns: value.num_cols_targeted_system_display_actual_peak_luminance)
        masteringPeakGrid = value.mastering_display_actual_peak_luminance_flag == 0 ? [] : grid(
            value.mastering_display_actual_peak_luminance,
            rows: value.num_rows_mastering_display_actual_peak_luminance,
            columns: value.num_cols_mastering_display_actual_peak_luminance)
    }
}

/// Scene statistics and tone mapping for one HDR10+ processing window.
public struct HDR10PlusWindow: Sendable, Hashable, Codable {
    /// Upper-left and lower-right coordinates in x, y order.
    public let corners: [Rational]
    /// Ellipse center coordinates followed by inner major, outer major and outer minor radii.
    public let ellipse: [UInt16]
    /// Clockwise ellipse rotation in degrees.
    public let rotationAngle: UInt8
    /// Overlap processing mode.
    public let overlapProcessOption: UInt32
    /// Maximum scene component levels in RGB order.
    public let maxSCL: [Rational]
    /// Mean maximum RGB component.
    public let averageMaxRGB: Rational
    /// MaxRGB percentile values keyed by percentage.
    public let distribution: [UInt8: Rational]
    /// Fraction of bright pixels.
    public let fractionBrightPixels: Rational
    /// Tone curve knee coordinates, empty when tone mapping is absent.
    public let knee: [Rational]
    /// Bezier anchors in curve order.
    public let anchors: [Rational]
    /// Optional saturation mapping weight.
    public let saturationWeight: Rational?

    init(_ value: AVHDRPlusColorTransformParams) {
        func copy(_ ratio: AVRational) -> Rational { Rational(ratio.num, ratio.den) }
        corners = [value.window_upper_left_corner_x, value.window_upper_left_corner_y,
                   value.window_lower_right_corner_x, value.window_lower_right_corner_y].map(copy)
        ellipse = [value.center_of_ellipse_x, value.center_of_ellipse_y, value.semimajor_axis_internal_ellipse,
                   value.semimajor_axis_external_ellipse, value.semiminor_axis_external_ellipse]
        rotationAngle = value.rotation_angle
        overlapProcessOption = value.overlap_process_option.rawValue
        maxSCL = rationals(value.maxscl)
        averageMaxRGB = copy(value.average_maxrgb)
        let points = elements(value.distribution_maxrgb, AVHDRPlusPercentile.self)
        distribution = points.prefix(Int(value.num_distribution_maxrgb_percentiles)).reduce(into: [:]) {
            $0[$1.percentage] = copy($1.percentile)
        }
        fractionBrightPixels = copy(value.fraction_bright_pixels)
        knee = value.tone_mapping_flag == 0 ? [] : [copy(value.knee_point_x), copy(value.knee_point_y)]
        anchors = value.tone_mapping_flag == 0 ? [] :
            Array(rationals(value.bezier_curve_anchors).prefix(Int(value.num_bezier_curve_anchors)))
        saturationWeight = value.color_saturation_mapping_flag == 0 ? nil : copy(value.color_saturation_weight)
    }
}
