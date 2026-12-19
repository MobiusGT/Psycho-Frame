import CPsychoFramePlacebo
import CryptoKit
import Foundation

public struct SpikeError: Error, CustomStringConvertible {
    public let description: String
    init(_ message: String) { description = message }
}

public struct SpikeSample: Sendable {
    public let pixels: Data
    public let width: Int
    public let height: Int
    public let formats: String
    public let fallback: Bool
    public let compileMS: Double
    public let uploadMS: Double
    public let renderMS: Double
    public let downloadMS: Double
    public let downloads: Int
    public let metadata: Bool
    public let base: Bool
    public let enhancement: Bool

    public var metrics: String {
        String(format: "%@ fallback=%@ compile=%.3f upload=%.3f render=%.3f download=%.3f render+download=%.3f ms",
               formats, String(fallback), compileMS, uploadMS, renderMS, downloadMS, renderMS + downloadMS)
    }
}

public actor PlaceboSpikeRenderer {
    private let handle: OpaquePointer
    private var buffer = Data()
    public nonisolated let device: String
    public nonisolated let coldMS: Double

    public init() throws {
        let start = DispatchTime.now()
        guard let context = pf_create() else { throw SpikeError("KosmicKrisp Vulkan 1.4 unavailable") }
        handle = context
        device = String(cString: pf_device(context))
        coldMS = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
    }

    isolated deinit { pf_destroy(handle) }

    public nonisolated static var peakMB: Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_maxrss) / 1_000_000
    }

    private func render(_ kind: PFWorkload, _ width: Int, _ height: Int, _ stride: Int,
                        variant: Int32 = 0, strict: Bool = true) throws -> SpikeSample {
        let count = width * height * stride
        if buffer.count != count { buffer = Data(count: count) }
        let (ok, info) = buffer.withUnsafeMutableBytes { bytes in
            var details = PFMeasurement()
            let success = pf_render(handle, kind, Int32(width), Int32(height), variant, strict,
                                    bytes.baseAddress, count, &details)
            return (success, details)
        }
        if !ok && strict && info.fallback {
            throw PrecisionError.rejected(String(cString: info.intermediate))
        }
        guard ok, info.downloads == 1 else { throw SpikeError("Render failed for workload \(kind.rawValue)") }
        let formats = [info.input, info.intermediate, info.output].compactMap { pointer in
            pointer.map { String(cString: $0) }
        }.joined(separator: " -> ")
        // Data's copy-on-write storage keeps previously returned frames immutable on reuse.
        return SpikeSample(pixels: buffer, width: width, height: height, formats: formats,
                           fallback: info.fallback, compileMS: info.compile_ms, uploadMS: info.upload_ms,
                           renderMS: info.render_ms, downloadMS: info.download_ms, downloads: Int(info.downloads),
                           metadata: info.metadata, base: info.base, enhancement: info.enhancement)
    }

    public func passthrough() throws -> SpikeSample {
        let baseline = try render(PFIdentity, 1024, 2, 8)
        let changed = try render(PFIdentity, 1024, 2, 8, variant: 1)
        for (index, sample) in [baseline, changed].enumerated() {
            try sample.pixels.withUnsafeBytes { bytes in
                for (offset, code) in bytes.bindMemory(to: UInt16.self).enumerated() {
                    let pixel = offset / 4
                    let expected = pixel % 1024 + (pixel == 511 ? index : 0)
                    guard code == (offset % 4 == 3 ? 65535 : expected) else {
                        throw SpikeError("Integer drift at \(pixel), component \(offset % 4): \(code)")
                    }
                }
            }
        }
        return baseline
    }

    private enum PrecisionError: Error { case rejected(String) }

    public func precision() throws -> String {
        let full = try render(PFPrecision, 8, 2, 16)
        let half = try render(PFPrecision, 8, 2, 16, variant: 1, strict: false)
        guard !full.fallback, half.fallback else { throw SpikeError("Incorrect fallback flags") }
        for (index, sample) in [full, half].enumerated() {
            try sample.pixels.withUnsafeBytes { raw in
                for (offset, value) in raw.bindMemory(to: Float.self).enumerated() where offset % 4 != 3 {
                    let input = 1 + Float(offset / 4 % 8) / 16384
                    let reference = ((index == 0 ? input : Float(Float16(input))) - 1) * 16384
                    guard value == reference else { throw SpikeError("Precision \(value) != \(reference)") }
                }
            }
        }
        do {
            _ = try render(PFPrecision, 8, 2, 16, variant: 1)
            throw SpikeError("Strict precision accepted FP16")
        } catch PrecisionError.rejected(let format) {
            return "\(full.formats), fallback=false, CPU Float matched 0...7, \(format) collapsed to 0 and rejected"
        }
    }

    public func ramp(ultraHD: Bool) throws -> SpikeSample {
        let size = ultraHD ? (3840, 2160) : (1920, 1080)
        _ = try render(PFRamp, size.0, size.1, 4)
        return try render(PFRamp, size.0, size.1, 4)
    }

    public func dolbyVision() throws -> String {
        let identity = try render(PFDolby, 32, 16, 16)
        let reshaped = try render(PFDolby, 32, 16, 16, variant: 1)
        let composed = try render(PFDolby, 32, 16, 16, variant: 2)
        let values = [identity, reshaped, composed].map { frame in
            frame.pixels.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
        }
        let reshape = values[1] - values[0]
        let delta = values[2] - values[1]
        let stages = "\(composed.formats) NLQ=\(composed.metadata) BL=\(composed.base) RPU delta=\(reshape) "
            + "EL supplied=\(composed.enhancement) FEL delta=\(delta)"
        guard values.allSatisfy(\.isFinite), composed.metadata, composed.base, composed.enhancement,
              !reshaped.enhancement, reshape < -0.0001, delta > 0.0001 else { throw SpikeError(stages) }
        return stages
    }

    public func debandHash(_ frame: Int32 = 100) throws -> String {
        let sample = try render(PFDeband, 256, 64, 8, variant: frame)
        return SHA256.hash(data: sample.pixels).map { String(format: "%02x", $0) }.joined()
    }

    public func debandMatrix() async throws -> String {
        let hash = try debandHash()
        guard try debandHash() == hash else { throw SpikeError("Repeat drift") }
        let seek = try [100, 500, 17, 100].map { try debandHash(Int32($0)) }
        guard seek.first == hash, seek.last == hash, Set(seek).count == 3 else { throw SpikeError("Seek or seed drift") }
        let fresh = try PlaceboSpikeRenderer()
        guard try await fresh.debandHash() == hash else { throw SpikeError("Fresh renderer drift") }
        guard pf_evict(handle), try debandHash() == hash else { throw SpikeError("Dispatch cache eviction drift") }
        return hash
    }
}
