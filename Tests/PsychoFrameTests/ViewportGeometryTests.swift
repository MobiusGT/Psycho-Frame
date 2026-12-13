import AVFoundation
import CoreGraphics
import Foundation
@testable import PsychoFrame
import QuartzCore
import ReelCore
import Testing

@Suite struct ViewportGeometryTests {
    @Test func cropAndAspectModesProduceExactContentRects() {
        // 160x96 coded, crop (top:2, bottom:4, left:6, right:10) => 144x90 active, SAR 4:3 => 192x90 DAR.
        let video = VideoGeometry(
            codedSize: VideoSize(width: 160, height: 96),
            pixelCrop: PixelCrop(top: 2, bottom: 4, left: 6, right: 10),
            sampleAspectRatio: Rational(4, 3)
        )
        let container = CGSize(width: 384, height: 384)

        let mkvDAR = ViewportGeometry(video: video, policy: .init(cropMode: .mkvPixelCrop, aspectMode: .displayDAR))
        #expect(mkvDAR.activePixelRect == CGRect(x: 6, y: 2, width: 144, height: 90))
        #expect(mkvDAR.presentationSize == CGSize(width: 192, height: 90))
        #expect(mkvDAR.videoContentRect(in: container) == CGRect(x: 0, y: 102, width: 384, height: 180))

        let mkvPAR = ViewportGeometry(video: video, policy: .init(cropMode: .mkvPixelCrop, aspectMode: .storagePAR))
        #expect(mkvPAR.presentationSize == CGSize(width: 144, height: 90))
        let parRect = mkvPAR.videoContentRect(in: container)
        #expect(abs(parRect.width - 384) < 1e-6)
        #expect(abs(parRect.height - 240) < 1e-6)
        #expect(abs(parRect.minY - 72) < 1e-6)

        let rawPAR = ViewportGeometry(video: video, policy: .init(cropMode: .rawCoded, aspectMode: .storagePAR))
        #expect(rawPAR.activePixelRect == CGRect(x: 0, y: 0, width: 160, height: 96))
        let rawRect = rawPAR.videoContentRect(in: container)
        #expect(abs(rawRect.width - 384) < 1e-6)
        #expect(abs(rawRect.height - 230.4) < 1e-6)
    }

    @Test func zoomPanClampingAndBidirectionalCoordinateRoundTrips() throws {
        let video = VideoGeometry(
            codedSize: VideoSize(width: 1920, height: 1080),
            pixelCrop: PixelCrop(top: 20, bottom: 20, left: 40, right: 40),
            sampleAspectRatio: Rational(1, 1)
        )
        let container = CGSize(width: 1_920, height: 1_200)

        // Zoom out-of-range clamps cleanly; pan at zoom 1.0 clamps to .zero.
        let clampedIdentity = ViewportGeometry(
            video: video,
            policy: .default,
            transform: ViewportTransform(zoom: 0.25, pan: CGPoint(x: 500, y: -300))
        )
        #expect(clampedIdentity.clampedTransform(in: container) == ViewportTransform(zoom: 1.0, pan: .zero))

        // At zoom 2.0, pan clamps cleanly to exact overflow edges.
        let zoomed = ViewportGeometry(
            video: video,
            policy: .default,
            transform: ViewportTransform(zoom: 2.0, pan: CGPoint(x: 10_000, y: -10_000))
        )
        let clampedZoom = zoomed.clampedTransform(in: container)
        #expect(clampedZoom.zoom == 2.0)
        let rect = zoomed.videoContentRect(in: container)
        #expect(abs(rect.minX) < 1e-6)
        #expect(abs(rect.maxY - container.height) < 1e-6)

        // Round-trip viewPoint <-> videoPixel across crop, zoom, pan, and rotations.
        for rotation in [0, 90, 180, 270] {
            let rotatedVideo = VideoGeometry(
                codedSize: video.codedSize,
                pixelCrop: video.pixelCrop,
                sampleAspectRatio: Rational(4, 3),
                rotation: rotation
            )
            let geom = ViewportGeometry(
                video: rotatedVideo,
                policy: .init(cropMode: .mkvPixelCrop, aspectMode: .displayDAR),
                transform: ViewportTransform(zoom: 2.5, pan: CGPoint(x: 120, y: -80))
            )
            let content = geom.videoContentRect(in: container)
            let samplePoint = CGPoint(x: content.minX + content.width * 0.35, y: content.minY + content.height * 0.62)
            let pixel = try #require(geom.viewPointToVideoPixel(samplePoint, containerSize: container))
            #expect(geom.activePixelRect.contains(pixel))
            let back = try #require(geom.videoPixelToViewPoint(pixel, containerSize: container))
            #expect(abs(back.x - samplePoint.x) < 1e-6)
            #expect(abs(back.y - samplePoint.y) < 1e-6)
        }

        // Outside cropped region returns nil from videoPixelToViewPoint.
        #expect(clampedIdentity.videoPixelToViewPoint(CGPoint(x: 10, y: 500), containerSize: container) == nil)

        // PlayRes coordinate mapping with letterbox rejection.
        let plain16x9 = ViewportGeometry(
            video: VideoGeometry(codedSize: VideoSize(width: 1920, height: 1080)),
            policy: .default,
            transform: .identity
        )
        let playRes = CGSize(width: 1280, height: 720)
        // Video occupies y in [60, 1140] inside 1920x1200 container.
        #expect(plain16x9.viewPointToPlayRes(CGPoint(x: 960, y: 20), containerSize: container, playRes: playRes) == nil)
        let centerPlayRes = try #require(plain16x9.viewPointToPlayRes(CGPoint(x: 960, y: 600), containerSize: container, playRes: playRes))
        #expect(abs(centerPlayRes.x - 640) < 1e-6)
        #expect(abs(centerPlayRes.y - 360) < 1e-6)
        let topLeftPlayRes = try #require(plain16x9.viewPointToPlayRes(CGPoint(x: 0, y: 60), containerSize: container, playRes: playRes))
        #expect(abs(topLeftPlayRes.x) < 1e-6)
        #expect(abs(topLeftPlayRes.y) < 1e-6)
    }

    @Test @MainActor func controllerPublishesVideoContentRectAndSyncsDisplayLayer() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.tracks()

        let layer = AVSampleBufferDisplayLayer()
        layer.frame = CGRect(x: 0, y: 0, width: 384, height: 384)
        let controller = PsychoFrameController(configuration: .init(
            decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false
        ))
        controller.attach(displayLayer: layer)
        controller.updateViewportContainerSize(CGSize(width: 384, height: 384))

        try await controller.open(.file(url))
        // tracks() has 160x96 coded, crop (2, 4, 6, 10) => 144x90, SAR 4:3 => 192x90 DAR.
        #expect(controller.videoContentRect == CGRect(x: 0, y: 102, width: 384, height: 180))
        #expect(layer.magnificationFilter == .linear)
        #expect(layer.minificationFilter == .linear)
        #expect(!layer.preventsDisplaySleepDuringVideoPlayback)

        // Toggle aspectMode, cropMode, and scalingFilter at runtime.
        controller.viewportDisplayPolicy = ViewportDisplayPolicy(
            cropMode: .rawCoded,
            aspectMode: .storagePAR,
            scalingFilter: .nearest
        )
        #expect(layer.magnificationFilter == .nearest)
        #expect(layer.minificationFilter == .nearest)
        #expect(abs(controller.videoContentRect.height - 230.4) < 1e-5)

        // Ensure display overrides apply cleanly to VideoOutput while paused.
        let applied = await controller.syncDisplayOverrides(reapplyPausedFrame: true)
        #expect(applied)

        // Transform updates videoContentRect and PlayRes mappers consistently.
        controller.viewportTransform = ViewportTransform(zoom: 2.0, pan: CGPoint(x: 50, y: 0))
        #expect(abs(controller.videoContentRect.width - 768) < 1e-5)
        let center = CGPoint(x: 192, y: 192)
        let mappedPixel = try #require(controller.viewPointToVideoPixel(center, containerSize: CGSize(width: 384, height: 384)))
        let roundTripped = try #require(controller.videoPixelToViewPoint(mappedPixel, containerSize: CGSize(width: 384, height: 384)))
        #expect(abs(roundTripped.x - center.x) < 1e-5)
        #expect(abs(roundTripped.y - center.y) < 1e-5)
        #expect(controller.viewPointToPlayRes(center, containerSize: CGSize(width: 384, height: 384), playRes: CGSize(width: 1280, height: 720)) != nil)

        await controller.close()
        #expect(controller.videoContentRect == .zero)
    }
}
