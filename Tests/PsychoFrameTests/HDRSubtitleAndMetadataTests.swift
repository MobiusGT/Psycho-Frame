import CoreGraphics
import Foundation
import QuartzCore
@testable import PsychoFrame
import ReelCore
import ReelEngine
import Testing

@Suite @MainActor struct HDRSubtitleAndMetadataTests {
    @Test func hdr10HLGDolbyVisionProfile8AndYCbCrMatrixTelemetry() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }

        // 1. HDR10 (PQ) HEVC with SMPTE ST 2086 Mastering Display (P3 D65, 1000 nits) + MaxCLL 1000 / MaxFALL 400.
        let hdr10MP4 = try await fixtures.make("hdr10_pq.mp4", [
            "-f", "lavfi", "-i", "color=c=0x101010:s=160x96:r=24:d=0.5",
            "-pix_fmt", "yuv420p10le",
            "-c:v", "libx265",
            "-tag:v", "hvc1",
            "-x265-params",
            "log-level=error:pools=none:frame-threads=1:hdr-opt=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:"
                + "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400",
            "-color_range", "tv", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc"
        ])

        let hdr10Probe = try await PsychoFrameTools.probe(.file(hdr10MP4))
        let hdr10Color = try #require(hdr10Probe.color)
        #expect(hdr10Probe.dynamicRange == .hdr10)
        #expect(hdr10Color.isHDR)
        #expect(hdr10Color.primaries == "bt2020")
        #expect(hdr10Color.transferFunction == "smpte2084")
        #expect(hdr10Color.yCbCrMatrix == "bt2020nc")
        #expect(hdr10Color.yCbCrMatrixKind == .bt2020)
        #expect(hdr10Color.expectedASSYCbCrMatrixHeader(width: 160, height: 96) == "TV.2020")
        let mastering = try #require(hdr10Color.masteringDisplay)
        #expect(abs(mastering.maxLuminance - 1_000) < 0.01)
        #expect(abs(mastering.minLuminance - 0.0001) < 0.00005)
        #expect(mastering.primariesName == "P3 D65")
        let lightLevel = try #require(hdr10Color.contentLightLevel)
        #expect(lightLevel == ContentLightLevel(maxCLL: 1_000, maxFALL: 400))

        // 2. HLG HEVC (BT.2020 + ARIB STD-B67).
        let hlgMP4 = try await fixtures.make("hlg.mp4", [
            "-f", "lavfi", "-i", "color=c=0x101010:s=160x96:r=24:d=0.5",
            "-pix_fmt", "yuv420p10le",
            "-c:v", "libx265",
            "-tag:v", "hvc1",
            "-x265-params", "log-level=error:pools=none:frame-threads=1:repeat-headers=1:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc",
            "-color_range", "tv", "-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc"
        ])
        let hlgProbe = try await PsychoFrameTools.probe(.file(hlgMP4))
        let hlgColor = try #require(hlgProbe.color)
        #expect(hlgProbe.dynamicRange == .hlg)
        #expect(hlgColor.isHDR)
        #expect(hlgColor.transferFunction == "arib-std-b67")
        #expect(hlgColor.yCbCrMatrixKind == .bt2020)

        // 3. Dolby Vision Profile 8.1 (HDR10 fallback) & Profile 8.4 (HLG fallback).
        let dv81URL = fixtures.directory.appending(path: "dv81.mp4")
        try await Self.injectDolbyVisionBox(
            source: hdr10MP4,
            destination: dv81URL,
            config: DolbyVisionConfig(profile: 8, level: 6, rpu: true, el: false, bl: true, compatibilityID: 1)
        )
        let dv81Probe = try await PsychoFrameTools.probe(.file(dv81URL))
        let dv81 = try #require(dv81Probe.dolbyVision)
        #expect(dv81.profile == 8 && dv81.compatibilityID == 1)
        #expect(dv81Probe.dolbyVisionFallbackBase == .hdr10)
        #expect(dv81Probe.dynamicRange == .dolbyVision(dv81))
        #expect(dv81Probe.dynamicRange.isHDR)
        #expect(dv81Probe.color?.dolbyVision == dv81)
        #expect(dv81Probe.color?.dolbyVisionFallbackBase == .hdr10)

        let dv84URL = fixtures.directory.appending(path: "dv84.mp4")
        try await Self.injectDolbyVisionBox(
            source: hlgMP4,
            destination: dv84URL,
            config: DolbyVisionConfig(profile: 8, level: 6, rpu: true, el: false, bl: true, compatibilityID: 4)
        )
        let dv84Probe = try await PsychoFrameTools.probe(.file(dv84URL))
        #expect(dv84Probe.dolbyVision?.profile == 8 && dv84Probe.dolbyVision?.compatibilityID == 4)
        #expect(dv84Probe.dolbyVisionFallbackBase == .hlg)
        #expect(dv84Probe.dynamicRange.isHDR)

        // 4. Explicit YCbCr matrix reporting across BT.601 and BT.709 for ASS header mismatch auditing.
        let bt601URL = try await fixtures.make("sd601.mkv", [
            "-f", "lavfi", "-i", "color=c=gray:s=160x96:r=24:d=0.25",
            "-c:v", "ffv1", "-color_range", "tv", "-color_primaries", "smpte170m", "-color_trc", "smpte170m", "-colorspace", "smpte170m"
        ])
        let bt601Probe = try await PsychoFrameTools.probe(.file(bt601URL))
        #expect(bt601Probe.color?.yCbCrMatrixKind == .bt601)
        #expect(bt601Probe.color?.expectedASSYCbCrMatrixHeader(width: 160, height: 96) == "TV.601")
        #expect(bt601Probe.dynamicRange == .sdr)

        let bt709URL = try await fixtures.make("hd709.mkv", [
            "-f", "lavfi", "-i", "color=c=gray:s=160x96:r=24:d=0.25",
            "-c:v", "ffv1", "-color_range", "tv", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709"
        ])
        let bt709Probe = try await PsychoFrameTools.probe(.file(bt709URL))
        #expect(bt709Probe.color?.yCbCrMatrixKind == .bt709)
        #expect(bt709Probe.color?.expectedASSYCbCrMatrixHeader(width: 160, height: 96) == "TV.709")
    }

    @Test func subtitleOverlayStaysAnchoredToSDRReferenceWhiteOverHDR10Video() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let hdr10URL = try await fixtures.make("hdr_subs.mp4", [
            "-f", "lavfi", "-i", "color=c=black:s=320x180:r=24:d=1",
            "-pix_fmt", "yuv420p10le",
            "-c:v", "libx265",
            "-tag:v", "hvc1",
            "-x265-params",
            "log-level=error:pools=none:frame-threads=1:hdr-opt=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:"
                + "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400",
            "-color_range", "tv", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc"
        ])
        let sdrURL = try await fixtures.make("sdr_subs.mkv", [
            "-f", "lavfi", "-i", "color=c=black:s=320x180:r=24:d=1",
            "-c:v", "ffv1", "-color_range", "tv", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709"
        ])

        let whiteBoxASS = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 320
        PlayResY: 180
        YCbCr Matrix: TV.709

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica Neue,32,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,5,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:05.00,Default,,0,0,0,,{\\an5\\pos(160,90)\\p1}m 0 0 l 64 0 64 32 0 32{\\p0}
        """

        // Default BT.2408 reference white (203 nits, 1.0 EDR headroom) over HDR10 video.
        let standardController = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .offClockFrameCapture, .frameTelemetry],
            audioOutputEnabled: false,
            subtitleReferenceWhiteNits: 203.0
        ))
        let subtitleLayer = CALayer()
        subtitleLayer.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        subtitleLayer.contentsScale = 1.0
        standardController.attach(subtitleLayer: subtitleLayer)
        try await standardController.open(.file(hdr10URL))
        try await standardController.setLiveASSOverride(whiteBoxASS, slot: .primary)

        // Verify CALayer EDR isolation on macOS 27: strictly .standard dynamic range at 1.0 headroom.
        #expect(standardController.subtitleDynamicRangePolicy.isVideoHDR)
        #expect(standardController.subtitleDynamicRangePolicy.preferredLayerDynamicRange == .standard)
        #expect(standardController.subtitleDynamicRangePolicy.layerContentsHeadroom == 1.0)
        #expect(subtitleLayer.preferredDynamicRange == .standard)
        #expect(subtitleLayer.contentsHeadroom == 1.0)
        let contentSublayer = try #require(subtitleLayer.sublayers?.first)
        #expect(contentSublayer.preferredDynamicRange == .standard)
        #expect(contentSublayer.contentsHeadroom == 1.0)

        // Verify rendered subtitle texture & off-clock HDR capture are standard 8-bit sRGB (not extended HDR).
        let standardBitmap = try #require(await standardController.currentSubtitleBitmap())
        #expect(standardBitmap.image.colorSpace?.name == CGColorSpace.sRGB)
        #expect(standardBitmap.image.bitsPerComponent == 8)

        let standardCaptured = try await standardController.captureFrame(atMs: 250, includeSubtitles: true)
        #expect(standardCaptured.colorSpace?.name == CGColorSpace.sRGB)
        #expect(standardCaptured.bitsPerComponent == 8)
        let standardLuma = await Self.centerWhiteLuma(standardCaptured)
        #expect(standardLuma >= 250, "Expected 203-nit SDR reference white at ~255 sRGB, got \(standardLuma)")

        // Diagnostics also expose the parsed ASS YCbCr Matrix header for mismatch auditing against BT.2020 video.
        let diag = try #require(await standardController.subtitleDiagnostics())
        #expect(diag.activeYCbCrMatrix == .bt709TV)

        // Lowered subtitleReferenceWhiteNits (100 nits) dims #FFFFFF comfortably below SDR reference white over HDR10.
        let dimmedHDRController = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .offClockFrameCapture],
            audioOutputEnabled: false,
            subtitleReferenceWhiteNits: 100.0
        ))
        try await dimmedHDRController.open(.file(hdr10URL))
        try await dimmedHDRController.setLiveASSOverride(whiteBoxASS, slot: .primary)
        let dimmedCaptured = try await dimmedHDRController.captureFrame(atMs: 250, includeSubtitles: true)
        #expect(dimmedCaptured.colorSpace?.name == CGColorSpace.sRGB)
        let dimmedLuma = await Self.centerWhiteLuma(dimmedCaptured)
        #expect(dimmedLuma > 140 && dimmedLuma < 215, "Expected 100-nit subtitle over HDR to dim into comfortable sRGB (~186), got \(dimmedLuma)")

        // Same 100-nit config on SDR video leaves SDR subtitles untouched at full sRGB white.
        let sdrController = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .offClockFrameCapture],
            audioOutputEnabled: false,
            subtitleReferenceWhiteNits: 100.0
        ))
        try await sdrController.open(.file(sdrURL))
        try await sdrController.setLiveASSOverride(whiteBoxASS, slot: .primary)
        let sdrCaptured = try await sdrController.captureFrame(atMs: 250, includeSubtitles: true)
        let sdrLuma = await Self.centerWhiteLuma(sdrCaptured)
        #expect(sdrLuma >= 250, "Expected SDR video subtitle to stay at full sRGB white, got \(sdrLuma)")

        await standardController.close()
        await dimmedHDRController.close()
        await sdrController.close()
    }

    // MARK: - Helpers

    /// Appends a `dvvC` / `dvcC` box to the HEVC sample entry inside an FFmpeg-written MP4 (moov after mdat).
    @concurrent
    private nonisolated static func injectDolbyVisionBox(source: URL, destination: URL, config: DolbyVisionConfig) async throws {
        var data = try Data(contentsOf: source)
        let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]
        let hevcEntries: Set<String> = ["hvc1", "hev1"]

        func readU32(_ offset: Int) -> UInt32 {
            UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
        }
        func writeU32(_ offset: Int, _ value: UInt32) {
            data[offset] = UInt8((value >> 24) & 0xFF)
            data[offset + 1] = UInt8((value >> 16) & 0xFF)
            data[offset + 2] = UInt8((value >> 8) & 0xFF)
            data[offset + 3] = UInt8(value & 0xFF)
        }
        func fourCC(_ offset: Int) -> String {
            String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
        }
        func iterateBoxes(start: Int, end: Int) -> [(offset: Int, size: Int, kind: String)] {
            var list: [(Int, Int, String)] = []
            var pos = start
            while pos + 8 <= end {
                let rawSize = Int(readU32(pos))
                let kind = fourCC(pos + 4)
                let size = rawSize == 0 ? (end - pos) : rawSize
                guard size >= 8, pos + size <= end else { break }
                list.append((pos, size, kind))
                pos += size
            }
            return list
        }
        func findEntry(start: Int, end: Int, path: [Int]) -> (parents: [Int], entryOffset: Int, entrySize: Int)? {
            for box in iterateBoxes(start: start, end: end) {
                let nextPath = path + [box.offset]
                if containers.contains(box.kind) {
                    if let found = findEntry(start: box.offset + 8, end: box.offset + box.size, path: nextPath) {
                        return found
                    }
                } else if box.kind == "stsd" {
                    for entry in iterateBoxes(start: box.offset + 16, end: box.offset + box.size) where hevcEntries.contains(entry.kind) {
                        return (nextPath, entry.offset, entry.size)
                    }
                }
            }
            return nil
        }

        guard let moov = iterateBoxes(start: 0, end: data.count).first(where: { $0.kind == "moov" }),
              let found = findEntry(start: moov.offset + 8, end: moov.offset + moov.size, path: [moov.offset]) else {
            throw EngineError.openFailed("Could not locate HEVC stsd entry in MP4")
        }

        let payload = DolbyVisionProbe.configurationBox(config)
        let boxName = DolbyVisionProbe.configurationBoxName(profile: config.profile)
        var box = Data()
        let boxLen = UInt32(8 + payload.count)
        box.append(contentsOf: [
            UInt8((boxLen >> 24) & 0xFF), UInt8((boxLen >> 16) & 0xFF), UInt8((boxLen >> 8) & 0xFF), UInt8(boxLen & 0xFF)
        ])
        box.append(contentsOf: boxName.utf8)
        box.append(payload)

        let insertAt = found.entryOffset + found.entrySize
        data.insert(contentsOf: box, at: insertAt)
        writeU32(found.entryOffset, readU32(found.entryOffset) + boxLen)
        for parentOffset in found.parents {
            writeU32(parentOffset, readU32(parentOffset) + boxLen)
        }
        try data.write(to: destination)
    }

    @concurrent
    private nonisolated static func centerWhiteLuma(_ image: CGImage) async -> Int {
        let w = image.width
        let h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: raw.baseAddress,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                  ) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let offset = ((h / 2) * w + (w / 2)) * 4
        let b = Int(bytes[offset])
        let g = Int(bytes[offset + 1])
        let r = Int(bytes[offset + 2])
        return (r + g + b) / 3
    }
}
