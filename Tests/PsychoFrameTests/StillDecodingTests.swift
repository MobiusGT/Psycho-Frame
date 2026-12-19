import CoreVideo
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PsychoFrame

struct StillDecodingTests {
    private func fixture(_ type: UTType, bits: Int = 8, orientation: Int = 1) throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let bytes = Data(repeating: 123, count: 64 * 48 * 3 * bits / 8)
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let image = try #require(CGImage(width: 64, height: 48, bitsPerComponent: bits, bitsPerPixel: 3 * bits,
            bytesPerRow: 64 * 3 * bits / 8, space: space, bitmapInfo: CGBitmapInfo(rawValue: 0),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return output as Data
    }

    @Test(arguments: [8, 16]) func managedPNG(depth: Int) throws {
        let decoded = try PsychoFrameTools.decodeStillImage(from: fixture(.png, bits: depth))
        #expect(decoded.input.size == VideoSize(width: 64, height: 48))
        #expect(decoded.input.color.bitDepth == depth)
        #expect(decoded.iccProfile?.data.isEmpty == false)
        #expect(decoded.input.alphaMode == .none)
        #expect(decoded.input.data.first == 123)
    }

    @Test func heifFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".heic")
        defer { try? FileManager.default.removeItem(at: url) }
        try fixture(.heic).write(to: url)
        let still = try await PsychoFrameTools.decodeStillImage(from: url)
        #expect(still.input.size == VideoSize(width: 64, height: 48))
        #expect(still.input.data.count == still.input.bytesPerRow * 48)
    }

    @Test func avifImage() throws {
        let avifType = try #require(UTType("public.avif"))
        let still = try PsychoFrameTools.decodeStillImage(from: fixture(avifType))
        #expect(still.input.size == VideoSize(width: 64, height: 48))
        #expect(still.input.data.count == still.input.bytesPerRow * 48)
        let frame = try still.makeSoftwareVideoFrame()
        #expect(frame.codedSize == VideoSize(width: 64, height: 48))
    }

    @Test func hdrGainMapAuxiliaryPreservedAlongsideBaseImage() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let bytes = Data(repeating: 123, count: 64 * 48 * 3)
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let image = try #require(CGImage(width: 64, height: 48, bitsPerComponent: 8, bitsPerPixel: 24,
            bytesPerRow: 64 * 3, space: space, bitmapInfo: CGBitmapInfo(rawValue: 0),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)

        let metadata = CGImageMetadataCreateMutable()
        CGImageMetadataRegisterNamespaceForPrefix(metadata, "http://ns.apple.com/HDRGainMap/1.0/" as CFString, "HDRGainMap" as CFString, nil)
        CGImageMetadataSetValueWithPath(metadata, nil, "HDRGainMap:HDRGainMapVersion" as CFString, 131_072 as CFNumber)
        CGImageMetadataSetValueWithPath(metadata, nil, "HDRGainMap:HDRGainMapHeadroom" as CFString, 2.0 as CFNumber)
        let auxDescription: [CFString: Any] = [
            kCGImagePropertyWidth: 32,
            kCGImagePropertyHeight: 24,
            kCGImagePropertyBytesPerRow: 32,
            kCGImagePropertyPixelFormat: kCVPixelFormatType_OneComponent8
        ]
        let auxInfo: [CFString: Any] = [
            kCGImageAuxiliaryDataInfoData: Data(repeating: 128, count: 32 * 24) as CFData,
            kCGImageAuxiliaryDataInfoDataDescription: auxDescription as CFDictionary,
            kCGImageAuxiliaryDataInfoMetadata: metadata
        ]
        CGImageDestinationAddAuxiliaryDataInfo(destination, kCGImageAuxiliaryDataTypeHDRGainMap, auxInfo as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))

        let still = try PsychoFrameTools.decodeStillImage(from: output as Data)
        #expect(still.input.size == VideoSize(width: 64, height: 48))
        #expect(try still.makeSoftwareVideoFrame().codedSize == VideoSize(width: 64, height: 48))
        let gainMap = try #require(still.gainMap)
        #expect(gainMap.type == (kCGImageAuxiliaryDataTypeHDRGainMap as String))
        let plistData = try #require(gainMap.dataDescription)
        let parsed = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        #expect(parsed?[kCGImagePropertyWidth as String] as? Int == 32)
        #expect(parsed?[kCGImagePropertyHeight as String] as? Int == 24)
        let xmp = String(decoding: try #require(gainMap.metadata), as: UTF8.self)
        #expect(xmp.contains("HDRGainMapHeadroom"))
    }

    @Test func exifOrientation() throws {
        let still = try PsychoFrameTools.decodeStillImage(from: fixture(.jpeg, orientation: 6))
        #expect(still.input.orientation == .right)
        let sample = try PsychoFrameTools.sampleFrameColor(in: still.input, at: .zero)
        #expect(sample.sourcePixelCoordinate == CGPoint(x: 0, y: 47))
    }

    @Test func alphaAssociation() throws {
        let input = try HostPixelBufferInput(size: .init(width: 1, height: 1), storage: .rgba8,
            data: Data([200, 100, 50, 128]), bytesPerRow: 4, alphaMode: .straight,
            color: .init(primaries: "bt709", transferFunction: "iec61966-2-1"))
        let png = try PsychoFrameTools.encodeStillPNG(input, options: .init(configuration: stillConfiguration, mode: .sdrToneMapped()))
        let straight = try PsychoFrameTools.decodeStillImage(from: png.pngData)
        let associated = try PsychoFrameTools.decodeStillImage(from: png.pngData, options: .init(alphaMode: .premultiplied))
        #expect(straight.input.data == input.data && straight.input.alphaMode == .straight)
        #expect(associated.input.data == Data([100, 50, 25, 128]))
        #expect(associated.input.alphaMode == .premultiplied)
        #expect(try associated.makeSoftwareVideoFrame().planes.first?.components == 4)
    }

    @Test func limitsAndCorruption() throws {
        var png = try fixture(.png)
        for options in [StillImageDecodeOptions(maximumDimension: 47), .init(maximumPixelCount: 3000), .init(maximumBytes: 2000)] {
            #expect(throws: StillImageError.sizeLimitExceeded) { try PsychoFrameTools.decodeStillImage(from: png, options: options) }
        }
        #expect(throws: StillImageError.invalidImage) { try PsychoFrameTools.decodeStillImage(from: png.dropLast()) }
        png[21] ^= 1
        #expect(throws: StillImageError.invalidImage) { try PsychoFrameTools.decodeStillImage(from: png) }
    }
}
