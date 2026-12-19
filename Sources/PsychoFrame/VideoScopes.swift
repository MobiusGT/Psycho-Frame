import CoreVideo
import Foundation
import Metal
import ReelCore
import ReelEngine
import simd

/// Independently selectable measurements of the cropped source raster.
public enum VideoScopeKind: Sendable, CaseIterable, Hashable {
    /// Inspect a single pixel.
    case pixelProbe
    /// Classify display luminance in nits.
    case falseColor
    /// Plot nonlinear luma by horizontal position.
    case waveform
    /// Plot encoded red, green and blue separately.
    case parade
    /// Plot normalized Cb and Cr density.
    case vectorscope
    /// Count and summarize luma and RGB samples.
    case histogram
}

/// Options for one scope pass. Dimensions are bounded to 2...1024.
public struct VideoScopeRequest: Sendable, Hashable {
    /// Measurements to allocate and compute.
    public var kinds: Set<VideoScopeKind>
    /// Top-left normalized coordinate inside the container crop, before display rotation.
    public var point: CGPoint
    /// Horizontal waveform and parade resolution per channel.
    public var columns: Int
    /// Vertical waveform and parade resolution.
    public var rows: Int
    /// Width and height of the chroma grid.
    public var size: Int
    /// Histogram resolution per channel.
    public var bins: Int
    /// Optional correction applied before measuring.
    public var colorOverride: ColorOverride?
    /// Reference display used for HLG signals.
    public var hlg: HLGDisplayAssumptions

    /// Selects all scopes by default, probing the center pixel.
    public init(kinds: Set<VideoScopeKind> = Set(VideoScopeKind.allCases), point: CGPoint = .init(x: 0.5, y: 0.5),
                columns: Int = 256, rows: Int = 256, size: Int = 256, bins: Int = 256,
                colorOverride: ColorOverride? = nil, hlg: HLGDisplayAssumptions = .init()) {
        self.kinds = kinds
        self.point = point
        self.columns = columns
        self.rows = rows
        self.size = size
        self.bins = bins
        self.colorOverride = colorOverride
        self.hlg = hlg
    }
}

/// A source pixel before display tone mapping.
public struct VideoScopePixelProbe: Sendable {
    /// Integer pixel location in the uncropped raster.
    public let sourcePixelCoordinate: CGPoint
    /// Native code values with chroma reconstructed at this pixel, absent for RGB.
    public let rawYCbCr: SIMD3<Double>?
    /// Range-expanded encoded RGB, retaining excursions beyond zero and one.
    public let normalizedRGB: SIMD3<Double>
    /// Linear display RGB in nits, using the sampler's reference white.
    public let linearRGB: SIMD3<Double>
    /// Display luminance including the PQ or HLG display transform.
    public let luminanceNits: Double?
}

/// A false-color interval ending at the next zone's lower bound.
public struct FalseColorZone: Sendable {
    /// Short legend label.
    public let label: String
    /// Inclusive start in cd/m². Negative excursions use the first zone.
    public let minimumNits: Double
    /// Opaque red, green, blue and alpha bytes.
    public let rgba: SIMD4<UInt8>

    /// Reference zones ordered from crushed blacks through peak HDR highlights.
    public static let legend: [Self] = [
        .init(label: "Crush", minimumNits: 0, rgba: [33, 12, 64, 255]),
        .init(label: "Shadows", minimumNits: 0.1, rgba: [44, 80, 230, 255]),
        .init(label: "18% gray", minimumNits: 15, rgba: [52, 204, 120, 255]),
        .init(label: "Midtones", minimumNits: 22, rgba: [133, 139, 150, 255]),
        .init(label: "SDR white", minimumNits: 95, rgba: [235, 235, 235, 255]),
        .init(label: "203", minimumNits: 200, rgba: [40, 220, 240, 255]),
        .init(label: "400", minimumNits: 390, rgba: [255, 230, 32, 255]),
        .init(label: "1,000", minimumNits: 980, rgba: [255, 131, 12, 255]),
        .init(label: "4,000", minimumNits: 3_950, rgba: [245, 35, 42, 255]),
        .init(label: "10,000", minimumNits: 9_900, rgba: [255, 40, 207, 255])
    ]
}

/// Tightly packed, top-left origin RGBA8 image of the active raster.
public struct VideoScopeFalseColorHeatmap: Sendable {
    /// Active width in pixels.
    public let width: Int
    /// Active height in pixels.
    public let height: Int
    /// Four bytes per pixel in row order.
    public let rgba8: Data
    /// Thresholds and colors used for this image.
    public var legend: [FalseColorZone] { FalseColorZone.legend }
}

/// Row-major waveform with black in row zero.
public struct VideoScopeWaveform: Sendable {
    /// Number of horizontal position buckets.
    public let columns: Int
    /// Number of signal buckets.
    public let rows: Int
    /// Pixel counts indexed by row times columns plus column.
    public let counts: [UInt32]
    /// Range-expanded encoded signal interval.
    public let axis: ClosedRange<Double> = 0...1
}

/// Equal-sized waveforms in left-to-right display order.
public struct VideoScopeParade: Sendable {
    /// Red signal.
    public let red: VideoScopeWaveform
    /// Green signal.
    public let green: VideoScopeWaveform
    /// Blue signal.
    public let blue: VideoScopeWaveform
}

/// Position of a 75 percent color bar on the active matrix.
public struct VectorscopeGraticuleTarget: Sendable {
    /// Color abbreviation.
    public let label: String
    /// Normalized Cb (x) and Cr (y), neutral at (0.5, 0.5).
    public let point: CGPoint
}

/// Chroma density using the effective YCbCr matrix.
public struct VideoScopeVectorscope: Sendable {
    /// Width and height in bins.
    public let size: Int
    /// Row-major counts with Cr increasing by row and Cb by column.
    public let counts: [UInt32]
    /// Color bars calculated with the same matrix as the signal.
    public let targets: [VectorscopeGraticuleTarget]
}

/// Histogram and unquantized statistics for one encoded channel.
public struct VideoScopeChannel: Sendable {
    /// Counts from black to white with excursions folded into the end bins.
    public let counts: [UInt32]
    /// Lowest signal value.
    public let minimum: Double
    /// Highest signal value.
    public let maximum: Double
    /// Arithmetic mean before binning.
    public let mean: Double
    /// Number of samples strictly outside the normalized interval.
    public let clippedPixels: Int
}

/// Four independent channel histograms.
public struct VideoScopeHistogram: Sendable {
    /// Matrix-weighted nonlinear luma.
    public let luma: VideoScopeChannel
    /// Encoded red.
    public let red: VideoScopeChannel
    /// Encoded green.
    public let green: VideoScopeChannel
    /// Encoded blue.
    public let blue: VideoScopeChannel
}

/// Results from one frame. Unrequested measurements are nil.
public struct VideoScopes: Sendable {
    /// Source tags and effective overrides.
    public let colorProvenance: ColorMetadataProvenance
    /// Selected source pixel.
    public let pixelProbe: VideoScopePixelProbe?
    /// Luminance classification.
    public let falseColor: VideoScopeFalseColorHeatmap?
    /// Luma distribution by column.
    public let waveform: VideoScopeWaveform?
    /// RGB distribution by column.
    public let parade: VideoScopeParade?
    /// Chroma distribution.
    public let vectorscope: VideoScopeVectorscope?
    /// Signal statistics.
    public let histogram: VideoScopeHistogram?
}

private struct Moments {
    var low = SIMD4<Double>(repeating: .infinity)
    var high = SIMD4<Double>(repeating: -.infinity)
    var total = SIMD4<Double>.zero
    var clipped = SIMD4<Double>.zero

    mutating func add(_ sample: SIMD4<Double>) {
        low = simd_min(low, sample)
        high = simd_max(high, sample)
        total += sample
        for i in 0..<4 where sample[i] < 0 || sample[i] > 1 { clipped[i] += 1 }
    }
}

// All offsets are in 32-bit words. Inactive outputs do not occupy storage.
private struct ScopePass {
    let request: VideoScopeRequest
    let evidence: ColorMetadataProvenance
    let pipeline: ColorPipeline
    let conversion: YCbCrConversion
    let crop: VideoCropRect
    let point: SIMD2<Int>
    let wave, parade, vector, hist, heat, count: Int
    var pixels: Int { crop.width * crop.height }
    var area: Int { request.columns * request.rows }

    init(_ request: VideoScopeRequest, evidence: ColorMetadataProvenance, crop: VideoCropRect,
         pipeline: ColorPipeline, conversion: YCbCrConversion) throws {
        guard [request.columns, request.rows, request.bins, request.size].allSatisfy({ (2...1024).contains($0) }),
              request.point.x.isFinite, request.point.y.isFinite, crop.width > 0, crop.height > 0,
              crop.width <= (1 << 26) / crop.height else { throw PixelBufferError.invalidDimensions }
        self.request = request
        self.crop = crop
        self.pipeline = pipeline
        self.evidence = evidence
        self.conversion = conversion
        func index(_ x: Double, _ n: Int) -> Int { min(n - 1, Int(max(0, min(1, x)) * Double(n))) }
        point = SIMD2(crop.x + index(request.point.x, crop.width), crop.y + index(request.point.y, crop.height))
        var end = 0
        func reserve(_ kind: VideoScopeKind, _ length: Int) -> Int {
            guard request.kinds.contains(kind) else { return -1 }
            defer { end += length }
            return end
        }
        wave = reserve(.waveform, request.columns * request.rows)
        parade = reserve(.parade, 3 * request.columns * request.rows)
        vector = reserve(.vectorscope, request.size * request.size)
        hist = reserve(.histogram, 4 * request.bins)
        heat = reserve(.falseColor, crop.width * crop.height)
        count = end
    }

    func probe(_ pixel: SourcePixel?) throws -> VideoScopePixelProbe? {
        guard let pixel else { return nil }
        let linear = pipeline.linear(pixel.rgb)
        guard pixel.rgb.finite, linear.finite else { throw PixelBufferError.invalidLuminance }
        return .init(sourcePixelCoordinate: CGPoint(x: point.x, y: point.y), rawYCbCr: pixel.raw,
                     normalizedRGB: pixel.rgb, linearRGB: linear, luminanceNits: pipeline.luminance(linear))
    }

    func chroma(_ rgb: RGB, _ y: Double) -> CGPoint {
        let w = conversion.weights
        return CGPoint(x: 0.5 + (rgb.z - y) / (2 * (1 - w.z)), y: 0.5 + (rgb.x - y) / (2 * (1 - w.x)))
    }

    func targets() -> [VectorscopeGraticuleTarget] {
        let bars: [RGB] = [[1, 0, 0], [1, 0, 1], [0, 0, 1], [0, 1, 1], [0, 1, 0], [1, 1, 0]]
        return zip(["R", "Mg", "B", "Cy", "G", "Y"], bars).map { name, rgb in
            .init(label: name, point: chroma(rgb * 0.75, dot(rgb * 0.75, conversion.weights)))
        }
    }

    func result(_ data: UnsafeBufferPointer<UInt32>, _ stats: Moments, _ pixel: SourcePixel?) throws -> VideoScopes {
        func slice(_ offset: Int, _ length: Int) -> [UInt32] { Array(data[offset..<(offset + length)]) }
        func channel(_ i: Int) -> VideoScopeChannel {
            .init(counts: slice(hist + i * request.bins, request.bins), minimum: stats.low[i], maximum: stats.high[i],
                  mean: stats.total[i] / Double(pixels), clippedPixels: Int(stats.clipped[i]))
        }
        func plot(_ offset: Int) -> VideoScopeWaveform {
            .init(columns: request.columns, rows: request.rows, counts: slice(offset, area))
        }
        var image: VideoScopeFalseColorHeatmap?
        if heat >= 0, let base = data.baseAddress {
            image = .init(width: crop.width, height: crop.height, rgba8: Data(bytes: base + heat, count: pixels * 4))
        }
        return try .init(colorProvenance: evidence, pixelProbe: probe(pixel), falseColor: image,
                         waveform: wave < 0 ? nil : plot(wave),
                         parade: parade < 0 ? nil : .init(red: plot(parade), green: plot(parade + area), blue: plot(parade + 2 * area)),
                         vectorscope: vector < 0 ? nil : .init(size: request.size, counts: slice(vector, request.size * request.size), targets: targets()),
                         histogram: hist < 0 ? nil : .init(luma: channel(0), red: channel(1), green: channel(2), blue: channel(3)))
    }

    func software(_ source: ColorSource) throws -> VideoScopes {
        let pixel = request.kinds.contains(.pixelProbe) ? try source.pixel(point.x, point.y) : nil
        var data = [UInt32](repeating: 0, count: count)
        var stats = Moments()
        if count > 0 {
            for y in 0..<crop.height {
                try Task.checkCancellation()
                for x in 0..<crop.width {
                    let rgb = try source.pixel(x + crop.x, y + crop.y).rgb
                    accumulate(rgb, x, y, &data, &stats)
                }
            }
        }
        return try data.withUnsafeBufferPointer { try result($0, stats, pixel) }
    }

    private func accumulate(_ rgb: RGB, _ x: Int, _ y: Int, _ data: inout [UInt32], _ stats: inout Moments) {
        func bin(_ v: Double, _ n: Int) -> Int { Int((min(1, max(0, v)) * Double(n - 1)).rounded()) }
        let luma = dot(rgb, conversion.weights)
        let column = x * request.columns / crop.width
        if wave >= 0 { data[wave + bin(luma, request.rows) * request.columns + column] += 1 }
        if parade >= 0 {
            for i in 0..<3 { data[parade + area * i + bin(rgb[i], request.rows) * request.columns + column] += 1 }
        }
        if vector >= 0 {
            let uv = chroma(rgb, luma)
            data[vector + bin(uv.y, request.size) * request.size + bin(uv.x, request.size)] += 1
        }
        if hist >= 0 {
            let sample = SIMD4(luma, rgb.x, rgb.y, rgb.z)
            stats.add(sample)
            for i in 0..<4 { data[hist + request.bins * i + bin(sample[i], request.bins)] += 1 }
        }
        if heat >= 0 {
            let nits = pipeline.luminance(pipeline.linear(rgb))
            let zones = FalseColorZone.legend
            let color = zones.last { $0.minimumNits <= nits } ?? zones[0]
            data[heat + y * crop.width + x] = unsafeBitCast(color.rgba, to: UInt32.self)
        }
    }
}

private struct ScopeTextures {
    let first: any MTLTexture
    let uv: (any MTLTexture)?
    let v: (any MTLTexture)?
    let mode: Int
    let bits: Int
    let shift: Int

    init(_ frame: TappedMetalFrame) {
        first = frame.lumaTexture
        uv = frame.chromaTexture ?? frame.chromaUTexture
        v = frame.chromaVTexture
        mode = uv == nil ? 1 : v == nil ? 2 : 3
        bits = frame.validBitDepth
        shift = frame.bitAlignment == .msb ? frame.bitDepth - bits : 0
    }

    init(rgba: any MTLTexture) throws {
        switch rgba.pixelFormat {
        case .rgba8Unorm, .bgra8Unorm, .rgba16Float, .rgba32Float: bits = 8
        case .rgba16Unorm: bits = 16
        default: throw MetalFrameTapError.unsupportedLayout
        }
        guard rgba.textureType == .type2D else { throw MetalFrameTapError.unsupportedLayout }
        first = rgba
        uv = nil
        v = nil
        mode = 0
        shift = 0
    }
}

private final class ScopeKernel {
    let queue: any MTLCommandQueue
    let state: any MTLComputePipelineState
    private var dataBuffer: (any MTLBuffer)?
    private var statsBuffer: (any MTLBuffer)?

    init(_ device: any MTLDevice) throws {
        let library = try device.makeLibrary(source: Self.source, options: nil)
        guard let function = library.makeFunction(name: "scopes"), let queue = device.makeCommandQueue()
        else { throw MetalFrameTapError.unavailable }
        state = try device.makeComputePipelineState(function: function)
        self.queue = queue
    }

    var allocatedBytes: Int { (dataBuffer?.length ?? 0) + (statsBuffer?.length ?? 0) }

    func buffers(dataBytes: Int, statsBytes: Int) throws -> (data: any MTLBuffer, stats: any MTLBuffer) {
        let data = try acquire(&dataBuffer, minimumBytes: max(4, dataBytes))
        let stats = try acquire(&statsBuffer, minimumBytes: max(16, statsBytes))
        return (data, stats)
    }

    private func acquire(_ slot: inout (any MTLBuffer)?, minimumBytes: Int) throws -> any MTLBuffer {
        // Reuse shared buffers across sustained polling while releasing oversized buffers
        // (for example, after switching from a large false-color heatmap back to a histogram).
        if let existing = slot, existing.length >= minimumBytes,
           existing.length <= max(minimumBytes * 4, 64 * 1024) {
            return existing
        }
        slot = nil
        guard let fresh = queue.device.makeBuffer(length: minimumBytes, options: .storageModeShared) else {
            throw MetalFrameTapError.unavailable
        }
        slot = fresh
        return fresh
    }

    // Each thread reduces up to 64 samples. Interleaving threads keeps adjacent texture reads contiguous.
    static let source = """
    #include <metal_stdlib>
    using namespace metal;
    int binOf(float v, int n) { return int(saturate(v) * (n - 1) + 0.5f); }
    void hit(device atomic_uint *p, int i) { atomic_fetch_add_explicit(p+i, 1u, memory_order_relaxed); }
    float2 chroma(texture2d<float, access::read> u, texture2d<float, access::read> v,
                  int2 p, int mode, float factor, float divisor, uint mask) {
        uint2 q = uint2(clamp(p, int2(0), int2(u.get_width(), u.get_height()) - 1));
        float2 c = mode == 2 ? u.read(q).rg : float2(u.read(q).r, v.read(q).r);
        return float2(uint2(round(c * factor) / divisor) & mask);
    }
    float3 light(float3 rgb, int transfer, float white, float3 hlg) {
        if (transfer == 1) {
            float3 p = pow(saturate(rgb), float3(32.0f/2523));
            return 10000 * pow(max(p-0.8359375f, 0.0f)/(18.8515625f-18.6875f*p), float3(16384.0f/2610));
        }
        if (transfer == 2) {
            float3 s = hlg.z+(1-hlg.z)*saturate(rgb);
            float3 e = select((exp((s-0.55991073f)/0.17883277f)+0.28466892f)/12, s*s/3, s<=0.5f);
            float l = dot(e, float3(0.2627f,0.678f,0.0593f));
            return l>0 ? e * hlg.x * pow(l, hlg.y-1) : float3(0);
        }
        if (transfer == 3) return rgb * white;
        if (transfer == 4) return white * select(pow(max((rgb+0.099f)/1.099f, 0.0f), float3(1/0.45f)), rgb/4.5f, rgb<0.081f);
        if (transfer == 5) return white * pow(max(rgb, 0.0f), float3(2.2f));
        return white * select(pow(max((rgb+0.055f)/1.055f, 0.0f), float3(2.4f)), rgb/12.92f, rgb<=0.04045f);
    }
    kernel void scopes(texture2d<float, access::read> a [[texture(0)]],
                       texture2d<float, access::read> u [[texture(1)]],
                       texture2d<float, access::read> v [[texture(2)]],
                       constant int *p [[buffer(0)]], constant float4 *f [[buffer(1)]],
                       device atomic_uint *data [[buffer(2)]], device float4 *stats [[buffer(3)]],
                       constant uint2 *zones [[buffer(4)]], uint tid [[thread_position_in_grid]]) {
        int width=p[2], height=p[3], cols=p[4], rows=p[5], size=p[6], bins=p[7];
        int wave=p[8], parade=p[9], vectorBase=p[10], hist=p[11], heat=p[12], mode=p[13];
        int threads=p[14], probe=p[15];
        float3 w=f[0].xyz, origin=f[1].xyz, scale=f[2].xyz;
        float factor=f[0].w, divisor=f[1].w;
        float4 lo=INFINITY, hi=-INFINITY, total=0, clipped=0;
        for (int i=p[16] ? probe : int(tid); i<width*height; i+=threads) {
            int2 pos=int2(i%width,i/width)+int2(p[0],p[1]);
            float3 raw=a.read(uint2(pos)).rgb, rgb=raw;
            if (mode != 0) {
                raw=float3(float(uint(round(raw.x*factor)/divisor) & uint(p[18])), origin.yz);
                if (mode >= 2) {
                    float2 uv=(float2(pos)-f[3].xy)*f[3].zw;
                    int2 q=int2(floor(uv));
                    float2 t=fract(uv);
                    float2 top=mix(chroma(u,v,q,mode,factor,divisor,p[18]),chroma(u,v,q+int2(1,0),mode,factor,divisor,p[18]),t.x);
                    float2 bot=mix(chroma(u,v,q+int2(0,1),mode,factor,divisor,p[18]),chroma(u,v,q+1,mode,factor,divisor,p[18]),t.x);
                    raw.yz=mix(top,bot,t.y);
                }
                float3 yuv=(raw-origin)/scale;
                rgb.r=yuv.x+2*(1-w.x)*yuv.z;
                rgb.b=yuv.x+2*(1-w.z)*yuv.y;
                rgb.g=(yuv.x-w.x*rgb.r-w.z*rgb.b)/w.y;
                if (yuv.y==0 && yuv.z==0) rgb=float3(yuv.x);
            } else if (p[19]) rgb=(raw*factor-origin.x)/scale.x;
            if (i==probe) stats[0]=float4(raw,0);
            if (p[16]) break;
            float y=dot(rgb,w);
            int col=(i%width)*cols/width;
            if (wave>=0) hit(data,wave+binOf(y,rows)*cols+col);
            if (parade>=0) for (int k=0;k<3;k++) hit(data,parade+(k*rows+binOf(rgb[k],rows))*cols+col);
            if (vectorBase>=0) {
                float2 c=0.5f+(rgb.br-y)/(2*(1-w.zx));
                hit(data,vectorBase+binOf(c.y,size)*size+binOf(c.x,size));
            }
            if (hist>=0) {
                float4 s=float4(y,rgb);
                for (int k=0;k<4;k++) hit(data,hist+k*bins+binOf(s[k],bins));
                total+=s; lo=min(lo,s); hi=max(hi,s);
                clipped+=select(float4(0),float4(1),(s<0)|(s>1));
            }
            if (heat>=0) {
                float nits=dot(light(rgb,p[17],f[2].w,f[5].xyz),f[4].xyz);
                int k=0;
                while (k+1<p[20] && nits>=as_type<float>(zones[k+1].x)) k++;
                atomic_store_explicit(data+heat+i,zones[k].y,memory_order_relaxed);
            }
        }
        if (hist>=0) {
            stats[1+4*tid]=lo; stats[2+4*tid]=hi; stats[3+4*tid]=total; stats[4+4*tid]=clipped;
        }
    }
    """
}

private extension ScopePass {
    var transfer: Int {
        switch pipeline.color.transferFunction {
        case "smpte2084": 1
        case "arib-std-b67": 2
        case "linear": 3
        case "bt709", "smpte170m", "bt2020-10", "bt2020-12": 4
        case "bt470m": 5
        default: 0
        }
    }

    func uniforms(_ textures: ScopeTextures) -> [SIMD4<Float>] {
        let siting = pipeline.color.chromaSiting
        let left = siting == .left || siting == .topLeft || siting == .bottomLeft
        let top = siting == .top || siting == .topLeft
        let bottom = siting == .bottom || siting == .bottomLeft
        let halfX = textures.uv?.width != textures.first.width
        let halfY = textures.uv?.height != textures.first.height
        let factor: Float = textures.bits > 8 || textures.first.pixelFormat == .r16Unorm ? 65535 : 255
        let hlg = pipeline.hlg
        let lift = sqrt(3 * pow(hlg.blackLift / hlg.nominalPeakNits, 1 / hlg.systemGamma))
        let columns = pipeline.to2020.columns
        let y = RGB(HDRColorMath.luma2020(columns.0), HDRColorMath.luma2020(columns.1), HDRColorMath.luma2020(columns.2))
        return [
            .init(SIMD3<Float>(conversion.weights), factor),
            .init(SIMD3<Float>(conversion.offset), Float(1 << textures.shift)),
            .init(SIMD3<Float>(conversion.scale), Float(pipeline.scale.white)),
            .init(halfX && !left ? 0.5 : 0, halfY && !top ? (bottom ? 1 : 0.5) : 0, halfX ? 0.5 : 1, halfY ? 0.5 : 1),
            .init(SIMD3<Float>(y), 0),
            .init(Float(hlg.nominalPeakNits), Float(hlg.systemGamma), Float(lift), 0)
        ]
    }

    func metal(_ textures: ScopeTextures, kernel: ScopeKernel) throws -> VideoScopes {
        try autoreleasepool {
            // Cap compute threads at 4,096 so stats reduction stays bounded (<= 256 KiB) even at 4K/8K.
            let threads = count == 0 ? 1 : min(4_096, (pixels + 63) / 64)
            let statsCount = 1 + (hist < 0 ? 0 : threads * 4)
            let (buffer, stats) = try kernel.buffers(dataBytes: max(1, count) * 4, statsBytes: statsCount * 16)
            guard let command = kernel.queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
            else { throw MetalFrameTapError.unavailable }
            if count > 0 { memset(buffer.contents(), 0, count * 4) }
            let probeIndex = request.kinds.contains(.pixelProbe) ? (point.y - crop.y) * crop.width + point.x - crop.x : -1
            let params = [crop.x, crop.y, crop.width, crop.height, request.columns, request.rows, request.size, request.bins,
                          wave, parade, vector, hist, heat, textures.mode, threads, probeIndex, count == 0 ? 1 : 0, transfer,
                          (1 << textures.bits) - 1, pipeline.color.range == .limited ? 1 : 0, FalseColorZone.legend.count].map(Int32.init)
            let zones = FalseColorZone.legend.map { SIMD2(Float($0.minimumNits).bitPattern, unsafeBitCast($0.rgba, to: UInt32.self)) }
            encoder.setComputePipelineState(kernel.state)
            encoder.setTexture(textures.first, index: 0)
            encoder.setTexture(textures.uv ?? textures.first, index: 1)
            encoder.setTexture(textures.v ?? textures.first, index: 2)
            encoder.setBytes(params, length: params.count * 4, index: 0)
            let floats = uniforms(textures)
            encoder.setBytes(floats, length: floats.count * 16, index: 1)
            encoder.setBuffer(buffer, offset: 0, index: 2)
            encoder.setBuffer(stats, offset: 0, index: 3)
            encoder.setBytes(zones, length: zones.count * 8, index: 4)
            let group = MTLSize(width: kernel.state.threadExecutionWidth, height: 1, depth: 1)
            encoder.dispatchThreads(.init(width: threads, height: 1, depth: 1), threadsPerThreadgroup: group)
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw command.error ?? MetalFrameTapError.unavailable }
            try Task.checkCancellation()
            let values = stats.contents().assumingMemoryBound(to: SIMD4<Float>.self)
            var moments = Moments()
            for i in stride(from: 1, to: statsCount, by: 4) {
                moments.low = simd_min(moments.low, SIMD4(values[i]))
                moments.high = simd_max(moments.high, SIMD4(values[i + 1]))
                moments.total += SIMD4(values[i + 2])
                moments.clipped += SIMD4(values[i + 3])
            }
            let pixel = probeIndex < 0 ? nil : sourcePixel(values[0], textures)
            return try withExtendedLifetime((buffer, stats)) {
                try result(.init(start: buffer.contents().assumingMemoryBound(to: UInt32.self), count: count), moments, pixel)
            }
        }
    }

    func sourcePixel(_ sample: SIMD4<Float>, _ textures: ScopeTextures) -> SourcePixel {
        var raw = RGB(Double(sample.x), Double(sample.y), Double(sample.z))
        if textures.mode != 0 { return .init(rgb: conversion.rgb(raw), raw: raw) }
        let factor = Double((1 << textures.bits) - 1)
        if [.rgba8Unorm, .bgra8Unorm, .rgba16Unorm].contains(textures.first.pixelFormat) {
            raw = (raw * factor).rounded(.toNearestOrAwayFromZero) / factor
        }
        if pipeline.color.range == .limited { raw = (raw * factor - conversion.offset.x) / conversion.scale.x }
        return .init(rgb: raw)
    }
}

/// Serializes scope passes and lazily caches a Metal pipeline for the input device.
/// Software and host inputs use the shared double-precision sampler without requiring Metal.
public actor VideoScopeEngine {
    private let enabled: Bool
    private var kernel: ScopeKernel?
    private var cache: CVMetalTextureCache?
    var hasPipeline: Bool { kernel != nil }
    var scratchBufferByteCount: Int { kernel?.allocatedBytes ?? 0 }

    /// Captures the capability gate without creating a device or allocating frame resources.
    public init(configuration: PsychoFrameConfiguration = .default) {
        enabled = configuration.isEnabled(.videoScopes)
    }

    private func check() throws {
        guard enabled else { throw TimelineError.disabled(.videoScopes) }
        try Task.checkCancellation()
    }

    /// Measures owned native planes using their valid bit depths and chroma siting.
    public func computeVideoScopes(for frame: SoftwareVideoFrame, request: VideoScopeRequest = .init()) throws -> VideoScopes {
        try check()
        return try software(.init(frame: frame, options: .init(hlgAssumptions: request.hlg, colorOverride: request.colorOverride)), request)
    }

    /// Measures packed host pixels using the supplied linear reference white and alpha mode.
    public func computeVideoScopes(for input: HostPixelBufferInput, request: VideoScopeRequest = .init()) throws -> VideoScopes {
        try check()
        return try software(.init(input: input, options: .init(hlgAssumptions: request.hlg, colorOverride: request.colorOverride)), request)
    }

    private func software(_ source: ColorSource, _ request: VideoScopeRequest) throws -> VideoScopes {
        try ScopePass(request, evidence: source.evidence, crop: source.crop, pipeline: source.pipeline,
                      conversion: source.conversion).software(source)
    }

    /// Reads native texture planes directly. The frame owns the backing buffers through completion.
    public func computeVideoScopes(for frame: TappedMetalFrame, request: VideoScopeRequest = .init()) throws -> VideoScopes {
        try check()
        return try withExtendedLifetime(frame) {
            try measure(.init(frame), frame.colorProvenance, frame.containerCropRect, request)
        }
    }

    /// Reads a shader-readable, straight-alpha RGBA8, BGRA8, RGBA16 UNorm or RGBA16/32 float texture.
    /// Keep the texture immutable until this call returns.
    public func computeVideoScopes(for texture: any MTLTexture, color: ColorMetadata,
                                   request: VideoScopeRequest = .init()) throws -> VideoScopes {
        try check()
        return try measure(.init(rgba: texture), .init(container: color), color.containerCropRect, request)
    }

    private func measure(_ textures: ScopeTextures, _ tags: ColorMetadataProvenance, _ rect: VideoCropRect?,
                         _ request: VideoScopeRequest) throws -> VideoScopes {
        let evidence = ColorMetadataProvenance(container: tags.container, bitstream: tags.bitstream, perFrame: tags.perFrame,
                                               override: request.colorOverride ?? tags.override)
        let color = evidence.effective
        let width = textures.first.width
        let height = textures.first.height
        let crop = rect ?? color.containerCropRect ?? VideoCropRect(x: 0, y: 0, width: width, height: height)
        guard crop.x >= 0, crop.y >= 0, crop.width > 0, crop.height > 0,
              crop.x <= width - crop.width, crop.y <= height - crop.height else { throw PixelBufferError.invalidDimensions }
        let pass = try ScopePass(request, evidence: evidence, crop: crop,
            pipeline: .init(color, scale: .sdrReferenceWhite(), hlg: request.hlg, target: 100),
            conversion: .init(matrix: color.resolvedYCbCrMatrixKind(width: width, height: height),
                              full: color.range == .full, bits: textures.bits))
        if request.kinds.isEmpty { return try pass.result(.init(start: nil, count: 0), Moments(), nil) }
        if kernel?.queue.device.registryID != textures.first.device.registryID {
            kernel = try ScopeKernel(textures.first.device)
        }
        guard let kernel else { throw MetalFrameTapError.unavailable }
        return try pass.metal(textures, kernel: kernel)
    }

    fileprivate func current(
        _ frame: TappedVideoFrame, containerColor: ColorMetadata, crop: VideoCropRect?, request: VideoScopeRequest
    ) throws -> VideoScopes? {
        try check()
        if cache == nil, let device = MTLCreateSystemDefaultDevice() {
            CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        }
        guard let cache else { return nil }
        defer { CVMetalTextureCacheFlush(cache, 0) }
        return try {
            let id = FrameIdentity(sourceID: UUID(), streamIndex: 0, normalizedTimelinePTS: frame.pts,
                                   decodePath: .hardware, timestampProvenance: .pts, timingConfidence: .exact)
            let tags = ColorMetadataProvenance(container: containerColor, perFrame: frame.metadata.color)
            guard let tap = try? frame.pixelBuffer.withUnsafeBuffer({
                try TappedMetalFrame(pixelBuffer: $0, cache: cache, identity: id, colorProvenance: tags, crop: crop)
            }) else { return nil }
            return try computeVideoScopes(for: tap, request: request)
        }()
    }
}

extension PsychoFrameTools {
    /// Runs one software scope pass with explicit host authorization.
    public static func computeVideoScopes(for frame: SoftwareVideoFrame, request: VideoScopeRequest = .init(),
                                          configuration: PsychoFrameConfiguration) async throws -> VideoScopes {
        try await VideoScopeEngine(configuration: configuration).computeVideoScopes(for: frame, request: request)
    }

    /// Runs one host pixel scope pass with explicit host authorization.
    public static func computeVideoScopes(for input: HostPixelBufferInput, request: VideoScopeRequest = .init(),
                                          configuration: PsychoFrameConfiguration) async throws -> VideoScopes {
        try await VideoScopeEngine(configuration: configuration).computeVideoScopes(for: input, request: request)
    }

    /// Measures a tapped frame. Reuse a dedicated engine for repeated calls.
    public static func computeVideoScopes(for frame: TappedMetalFrame, request: VideoScopeRequest = .init(),
                                          configuration: PsychoFrameConfiguration) async throws -> VideoScopes {
        try await VideoScopeEngine(configuration: configuration).computeVideoScopes(for: frame, request: request)
    }
}

extension PsychoFrameController {
    /// Pulls one live measurement, leaving the host in control of cadence and backpressure.
    /// Reuse an enabled engine across calls. Without a compatible frame tap or device, the
    /// shown timestamp is decoded off clock. A seek or load invalidates an outstanding pass.
    public func currentVideoScopes(request: VideoScopeRequest = .init(), using engine: VideoScopeEngine) async throws -> VideoScopes {
        guard configuration.isEnabled(.videoScopes) else { throw TimelineError.disabled(.videoScopes) }
        guard let player = self.engine, let source = activeSource, opening == nil else { throw EngineError.notOpen }
        let revision = seekRevision
        var options = request
        options.colorOverride = request.colorOverride ?? colorOverride
        let frame = await currentFrameSnapshot()
        var result: VideoScopes?
        if let frame {
            let inset = sourcePixelCrop
            let rect = VideoCropRect(x: inset.left, y: inset.top, width: frame.width - inset.left - inset.right,
                                     height: frame.height - inset.top - inset.bottom)
            result = try await engine.current(frame, containerColor: streamColor, crop: inset == .zero ? nil : rect, request: options)
        }
        if result == nil {
            guard let shown = await player.currentShownFrame(), let pts = rawPTS(for: shown) else { throw FrameExtractionError.outOfRange }
            let time = RationalTime(rawPTS: pts, startPTS: streamStartPTS, timebase: streamTimebase)
            let extractor = FrameExtractor(configuration: .init(source: source, av1FilmGrainPolicy: configuration.av1FilmGrainPolicy,
                                                                  packetIndex: packetIndex))
            guard let value = try await extractor.extractBatch([.init(target: .pts(time))]).first else {
                throw FrameExtractionError.outOfRange
            }
            result = try await engine.computeVideoScopes(for: value.frame, request: options)
        }
        guard let result, player === self.engine, revision == seekRevision else { throw CancellationError() }
        return result
    }
}
