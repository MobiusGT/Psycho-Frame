import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

extension SpikeSample {
    /// Compare both consumers against the same owned RGBA8 download, including every row.
    public func verifyRamp(png: URL) throws {
        guard downloads == 1, !fallback, pixels.count == width * height * 4 else {
            throw SpikeError("Expected a single RGBA8 readback")
        }
        let row = width * 4
        try pixels.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for channel in 0..<3 {
                guard bytes[channel] == 0, bytes[row - 4 + channel] >= 240 else {
                    throw SpikeError("Ramp endpoints \(bytes[channel])...\(bytes[row - 4 + channel])")
                }
                for offset in stride(from: channel + 4, to: row, by: 4) where bytes[offset] < bytes[offset - 4] {
                    throw SpikeError("Nonmonotonic ramp at \(offset / 4), channel \(channel)")
                }
            }
            guard let base = raw.baseAddress, memcmp(base, base + row, pixels.count - row) == 0 else {
                throw SpikeError("Inconsistent ramp rows")
            }
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = .shared
        guard let texture = MTLCreateSystemDefaultDevice()?.makeTexture(descriptor: descriptor) else {
            throw SpikeError("Metal texture allocation failed")
        }
        let region = MTLRegionMake2D(0, 0, width, height)
        try pixels.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw SpikeError("Missing pixels") }
            texture.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: row)
        }
        var check = Data(count: pixels.count)
        try check.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { throw SpikeError("Missing Metal comparison buffer") }
            texture.getBytes(base, bytesPerRow: row, from: region, mipmapLevel: 0)
        }
        guard check == pixels else { throw SpikeError("Metal texture mismatch") }
        let flags = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: row, space: space, bitmapInfo: CGBitmapInfo(rawValue: flags),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let writer = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw SpikeError("PNG setup failed") }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer), let reader = CGImageSourceCreateWithURL(png as CFURL, nil),
              let decoded = CGImageSourceCreateImageAtIndex(reader, 0, nil),
              decoded.width == width, decoded.height == height else { throw SpikeError("PNG readback failed") }
        try check.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: row, space: space, bitmapInfo: flags)
            else { throw SpikeError("PNG comparison context failed") }
            context.setBlendMode(.copy)
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(decoded, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        guard check == pixels else { throw SpikeError("PNG pixel mismatch") }
    }
}
