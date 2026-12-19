import Foundation
import Testing
import zlib
@testable import PsychoFrame

let stillConfiguration = PsychoFrameConfiguration(enabledCapabilities: [.hdrStillExport])

func floatStill(_ pixels: [Float], transfer: String = "smpte2084",
                crop: VideoCropRect? = nil) throws -> HostPixelBufferInput {
    let values = pixels.flatMap { [$0, $0, $0, Float(1)] }
    return try HostPixelBufferInput(size: .init(width: pixels.count, height: 1), storage: .rgba32Float,
        data: values.withUnsafeBytes { Data($0) }, bytesPerRow: pixels.count * 16,
        color: .init(primaries: "bt2020", transferFunction: transfer, bitDepth: 32, containerCropRect: crop),
        linearLuminanceScale: .absoluteNits)
}

struct HDRStillExportTests {
    private func chunks(_ data: Data) throws -> [String: [UInt8]] {
        let bytes = Array(data)
        #expect(Array(bytes.prefix(8)) == [137, 80, 78, 71, 13, 10, 26, 10])
        func number(_ start: Int) -> UInt32 {
            bytes[start..<(start + 4)].reduce(0) { $0 << 8 | UInt32($1) }
        }
        var i = 8
        var result = [String: [UInt8]]()
        var order = [String]()
        while i < bytes.count {
            try #require(i + 12 <= bytes.count)
            let end = i + 8 + Int(number(i))
            try #require(end + 4 <= bytes.count)
            let name = String(decoding: bytes[(i + 4)..<(i + 8)], as: UTF8.self)
            var crc = UInt32.max
            for byte in bytes[(i + 4)..<end] {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = crc & 1 == 1 ? crc >> 1 ^ 0xedb88320 : crc >> 1 }
            }
            #expect(~crc == number(end))
            order.append(name)
            result[name] = Array(bytes[(i + 8)..<end])
            i = end + 4
        }
        #expect(order == ["IHDR", "cICP", "mDCV", "cLLI", "IDAT", "IEND"].filter { result[$0] != nil })
        return result
    }

    @Test func disabled() throws {
        let input = try floatStill([0])
        #expect(throws: StillImageError.capabilityDisabled(.hdrStillExport)) {
            try PsychoFrameTools.encodeStillPNG(input)
        }
    }

    @Test func exactChunksAndPrecision() throws {
        let input = try floatStill([0.5, 0.5001])
        #expect(Float16(0.5) == Float16(0.5001))
        let options = HDRStillExportOptions(configuration: stillConfiguration, contentLightLevelPolicy: .preserveSource,
            masteringDisplay: .init(maxLuminance: 4000, minLuminance: 0.0005),
            contentLightLevel: .init(maxCLL: 1000, maxFALL: 100.0001))
        let result = try PsychoFrameTools.encodeStillPNG(input, options: options)
        let raw = try chunks(result.pngData)
        #expect(raw["IHDR"] == [0, 0, 0, 2, 0, 0, 0, 1, 16, 2, 0, 0, 0])
        #expect(raw["cICP"] == [9, 16, 0, 1])
        #expect(raw["mDCV"] == [138, 72, 57, 8, 33, 52, 155, 170, 25, 150, 8, 252,
                                61, 19, 64, 66, 2, 98, 90, 0, 0, 0, 0, 5])
        #expect(raw["cLLI"] == [0, 152, 150, 128, 0, 15, 66, 65])
        let idat = try #require(raw["IDAT"])
        var row = [UInt8](repeating: 0, count: 13)
        var size: UInt = 13
        let status = uncompress(&row, &size, idat, UInt(idat.count))
        try #require(status == Z_OK && size == 13)
        #expect(row[0] == 1)
        for i in 7...12 { row[i] &+= row[i - 6] }
        #expect(Array(row[1...2]) == [128, 0])
        #expect(Array(row[7...8]) == [128, 6])
        let decoded = try PsychoFrameTools.decodeStillImage(from: result.pngData)
        #expect(decoded.masteringDisplay == options.masteringDisplay)
        #expect(decoded.contentLightLevel == options.contentLightLevel)
        #expect(decoded.cICP == result.cICP)
        #expect(decoded.input.data.prefix(2) == Data([0, 128]))
    }

    @Test(arguments: [8, 16]) func integerPassthrough(bits: Int) throws {
        let input = try HostPixelBufferInput(size: .init(width: 1, height: 1), storage: bits == 8 ? .rgb8 : .rgb16,
            data: Data(repeating: 93, count: 3 * bits / 8), bytesPerRow: 3 * bits / 8,
            color: .init(primaries: "bt2020", transferFunction: "smpte2084", bitDepth: bits))
        let png = try PsychoFrameTools.encodeStillPNG(input, options: .init(configuration: stillConfiguration))
        let decoded = try PsychoFrameTools.decodeStillImage(from: png.pngData)
        #expect(decoded.input.data == Data(repeating: 93, count: 6))
    }

    @Test func lightPolicies() throws {
        let input = try floatStill([0, 100, 200], transfer: "linear")
        var options = HDRStillExportOptions(configuration: stillConfiguration)
        let result = try PsychoFrameTools.encodeStillPNG(input, options: options)
        let levels = try #require(result.cLLI)
        #expect(abs(levels.maxCLL - 200) < 0.02)
        #expect(abs(levels.maxFALL - 100) < 0.01)
        for policy in [PNGContentLightLevelPolicy.omit, .unknown] {
            options.contentLightLevelPolicy = policy
            let raw = try chunks(PsychoFrameTools.encodeStillPNG(input, options: options).pngData)
            #expect(raw["cLLI"] == nil)
        }
        options.contentLightLevelPolicy = .preserveSource
        options.contentLightLevel = levels
        let cropped = try floatStill([0, 1], crop: .init(x: 1, y: 0, width: 1, height: 1))
        let partial = try PsychoFrameTools.encodeStillPNG(cropped, options: options)
        #expect(partial.width == 1 && partial.cLLI == nil)
        #expect(!partial.provenance.result.warnings.isEmpty)
        options.mode = .sdrToneMapped()
        let sdr = try PsychoFrameTools.encodeStillPNG(input, options: options)
        #expect(sdr.cLLI == nil && sdr.provenance.processing.toneMapping == "BT.2390")
    }

    @Test func hlgAndSoftwareExport() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let options = HDRStillExportOptions(configuration: stillConfiguration, mode: .hdrHLG16Bit)
        let result = try await PsychoFrameTools.exportStillPNG(floatStill([1000], transfer: "linear"), to: url, options: options)
        #expect(try chunks(result.pngData)["cICP"] == [9, 18, 0, 1])
        let decoded = try await PsychoFrameTools.decodeStillImage(from: url)
        let frame = try decoded.makeSoftwareVideoFrame()
        let exported = try await PsychoFrameTools.exportStillPNG(frame, to: url, options: options)
        #expect(exported.pngData == result.pngData)
    }
}
