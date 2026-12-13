import AppKit
import AVFoundation
@testable import PsychoFrame
import SwiftUI
import Synchronization
import Testing

@Suite @MainActor struct ViewportTests {
    private func host<Content: View>(_ content: Content) -> NSHostingView<Content> {
        let view = NSHostingView(rootView: content)
        view.sizingOptions = []
        view.frame = CGRect(x: 0, y: 0, width: 384, height: 384)
        view.layoutSubtreeIfNeeded()
        return view
    }

    @Test func layoutTracksCropAspectZoomPanAndFilters() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let controller = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        var changes: [CGRect] = []
        let hosting = host(PsychoFrameViewport(controller: controller) { changes.append($0) })
        let surface = try #require(controller.viewportHost)
        let display = try #require(controller.displayLayer)
        let overlay = try #require(controller.subtitleLayerHost?.container)
        let content = try #require(controller.subtitleLayerHost?.contentLayer)
        #expect(hosting.window == nil)
        #expect(surface.isDescendant(of: hosting))
        #expect(!surface.acceptsFirstResponder)
        #expect(surface.hitTest(.zero) == nil)
        #expect(surface.clipsToBounds)
        #expect(surface.layer?.masksToBounds == true)
        #expect(surface.layer?.isGeometryFlipped == true)
        #expect(surface.layer?.sublayers == [display, overlay])
        #expect(display.preferredDynamicRange == .high)
        #expect(!display.preventsDisplaySleepDuringVideoPlayback)
        #expect(display.videoGravity == .resize)
        for layer in [overlay, content] {
            #expect(layer.preferredDynamicRange == .standard)
            #expect(layer.contentsHeadroom == 1)
        }
        #expect(changes.isEmpty)

        var expected: [CGRect] = []
        func check(_ rect: CGRect) async throws {
            expected.append(rect)
            try await waitForTimeline { changes.count >= expected.count }
            #expect(changes == expected)
            #expect(controller.videoContentRect == rect)
            #expect(display.frame == rect)
            #expect(overlay.frame == rect)
        }

        try await controller.open(.file(await fixtures.tracks()))
        try await check(CGRect(x: 0, y: 102, width: 384, height: 180))
        controller.viewportDisplayPolicy.aspectMode = .storagePAR
        try await check(CGRect(x: 0, y: 72, width: 384, height: 240))
        hosting.setFrameSize(CGSize(width: 320, height: 320))
        hosting.layoutSubtreeIfNeeded()
        try await check(CGRect(x: 0, y: 60, width: 320, height: 200))
        controller.viewportDisplayPolicy.cropMode = .rawCoded
        try await check(CGRect(x: 0, y: 64, width: 320, height: 192))
        await controller.play()
        controller.viewportTransform = .init(zoom: 4, pan: CGPoint(x: 30, y: -20))
        try await check(CGRect(x: -450, y: -244, width: 1280, height: 768))
        controller.viewportTransform.pan = CGPoint(x: -900, y: 900)
        try await check(CGRect(x: -960, y: 0, width: 1280, height: 768))
        for filter in [ScalingFilter.nearest, .linear] {
            controller.viewportDisplayPolicy.scalingFilter = filter
            let sampling: CALayerContentsFilter = filter == .nearest ? .nearest : .linear
            for layer in [display, overlay, content] {
                #expect(layer.magnificationFilter == sampling)
                #expect(layer.minificationFilter == sampling)
            }
        }
        for scale: CGFloat in [1, 2, 1] {
            surface.layer?.contentsScale = scale
            surface.viewDidChangeBackingProperties()
            #expect(display.contentsScale == scale)
            #expect(overlay.contentsScale == scale)
            #expect(content.contentsScale == scale)
            #expect(display.frame == controller.videoContentRect)
            #expect(overlay.frame == display.frame)
        }
        controller.viewportTransform.pan = CGPoint(x: -999, y: 999)
        await controller.displayOverrideSyncTask?.value
        #expect(changes == expected)
        await controller.close()
        try await check(.zero)
        withExtendedLifetime(hosting) {}
    }

    @Test func liveSubtitleUsesTheZoomedCanvasOnce() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.subtitleBoundingRects], audioOutputEnabled: false
        ))
        try await controller.open(.file(await fixtures.tracks()))
        let hosting = host(PsychoFrameViewport(controller: controller))
        defer { withExtendedLifetime(hosting) {} }
        let subtitle = try #require(controller.subtitleLayerHost)
        let overlay = try #require(subtitle.container)
        let track = try #require(controller.mediaInfo?.streams.first { $0.kind == .subtitle })
        try await controller.selectSubtitleTrack(track.index)
        controller.viewportTransform = .init(zoom: 2.5, pan: CGPoint(x: 12, y: 21))
        await controller.subtitleRefreshTask?.value
        let geometry = try #require(controller.viewportGeometry)
        let cue = try #require(controller.renderedSubtitleRects.first)
        let expected = cue.viewRect(in: hosting.bounds.size, using: geometry)
        let surfaceLayer = try #require(controller.viewportHost?.layer)
        #expect(overlay.contentsAreFlipped())
        let converted = overlay.convert(subtitle.contentLayer.frame, to: surfaceLayer)
        let actual = subtitle.contentLayer.frame.offsetBy(dx: overlay.frame.minX, dy: overlay.frame.minY)
        #expect(abs(actual.midX - expected.midX) < 1.5)
        #expect(abs(actual.midY - expected.midY) < 1.5)
        #expect(abs(converted.midX - expected.midX) < 1.5)
        #expect(abs(converted.midY - expected.midY) < 1.5)
        let image = try #require(controller.lastSubtitleOverlay?.bitmap?.image)
        #expect((subtitle.contentLayer.contents as AnyObject?) === image)
        #expect(image.colorSpace?.name == CGColorSpace.sRGB)
        #expect(overlay.frame == controller.videoContentRect)
        await controller.teardown()
        #expect(overlay.superlayer == nil)
    }

    @Test func controllerSwapDismantleAndReattachment() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.timeline(videoOnly: true)
        let first = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        let second = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        try await first.open(.file(url))
        let original = try #require(first.sessionDisplayLayer)
        var changes: [CGRect] = []
        let hosting = host(PsychoFrameViewport(controller: first) { changes.append($0) })
        try await waitForTimeline { changes == [first.videoContentRect] }
        let surface = try #require(first.viewportHost)
        #expect(first.displayLayer === original)
        let oldSubtitle = try #require(first.subtitleLayerHost?.contentLayer)
        await first.play()
        hosting.rootView = PsychoFrameViewport(controller: second) { changes.append($0) }
        hosting.layoutSubtreeIfNeeded()
        try await waitForTimeline { changes.last == .zero }
        #expect(changes.count == 2)
        #expect(second.viewportHost === surface)
        #expect(first.displayLayer == nil)
        #expect(first.subtitleLayerHost == nil)
        #expect(original.superlayer == nil)
        #expect(oldSubtitle.superlayer == nil)
        #expect(first.videoContentRect == .zero)
        try await second.open(.file(url))
        try await waitForTimeline { changes.last == second.videoContentRect }
        #expect(changes.count == 3)
        let other = try #require(second.displayLayer)
        #expect(other !== original)
        let replacement = host(PsychoFrameViewport(controller: first))
        #expect(first.displayLayer === original)
        #expect(original.superlayer === first.viewportHost?.layer)
        #expect(first.playbackState == .playing)
        let timebase = original.sampleBufferRenderer.timebase
        let reattachedAt = timebase.time.seconds
        try await waitForTimeline { timebase.time.seconds > reattachedAt + 0.08 }
        await second.teardown()
        #expect(other.superlayer == nil)
        #expect(second.viewportHost == nil)
        #expect(second.displayLayer == nil)
        await first.teardown()
        withExtendedLifetime((hosting, replacement)) {}
    }

    @Test(arguments: [true, false])
    func removingSwiftUISurfaceReleasesController(explicitTeardown: Bool) async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.timeline(videoOnly: true)
        weak var released: PsychoFrameController?
        func mountAndRemove(_ controller: PsychoFrameController) throws {
            try autoreleasepool {
                let hosting = host(AnyView(PsychoFrameViewport(controller: controller)))
                let display = try #require(controller.displayLayer)
                hosting.rootView = AnyView(EmptyView())
                hosting.layoutSubtreeIfNeeded()
                #expect(controller.viewportHost == nil)
                #expect(display.superlayer == nil)
                #expect(controller.subtitleLayerHost == nil)
            }
        }
        do {
            let controller = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
            released = controller
            try await controller.open(.file(url))
            await controller.play()
            try mountAndRemove(controller)
            if explicitTeardown { await controller.teardown() }
        }
        try await waitForTimeline { released == nil }
    }

    #if DEBUG
    @Test func activePlaybackOnlyInvalidatesTheClockLeaf() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.frameTelemetry], audioOutputEnabled: false
        ))
        let frames = Mutex(0)
        controller.setFrameMetadataHandler { _ in frames.withLock { $0 += 1 } }
        try await controller.open(.file(await fixtures.timeline(videoOnly: true)))
        let counts = BodyCounts()
        let hosting = host(PlaybackParent(controller: controller, counts: counts))
        let parent = counts.parent
        let viewport = counts.viewport
        try #require(parent > 0 && viewport > 0)
        let leaf = counts.leaf
        let initialFrames = frames.withLock { $0 }
        await controller.play()
        try await waitForTimeline {
            hosting.layoutSubtreeIfNeeded()
            return counts.leaf >= leaf + 4 && counts.seconds > 0.12 && frames.withLock { $0 >= initialFrames + 3 }
        }
        #expect(controller.playbackState == .playing)
        #expect(counts.parent == parent)
        #expect(counts.viewport == viewport)
        await controller.teardown()
    }
    #endif
}

#if DEBUG
@MainActor private final class BodyCounts {
    var parent = 0
    var viewport = 0
    var leaf = 0
    var seconds = 0.0
}

private struct PlaybackParent: View {
    let controller: PsychoFrameController
    let counts: BodyCounts

    var body: some View {
        counts.parent += 1
        var viewport = PsychoFrameViewport(controller: controller)
        viewport.onBodyEvaluation = { counts.viewport += 1 }
        return ZStack {
            viewport
            Timecode(clock: controller.clock, counts: counts)
        }
    }
}

private struct Timecode: View {
    let clock: PlaybackClock
    let counts: BodyCounts
    @State private var seconds = 0.0

    var body: some View {
        counts.leaf += 1
        counts.seconds = seconds
        return Text(seconds, format: .number).task(id: ObjectIdentifier(clock)) {
            for await time in clock.times(every: .milliseconds(16)) {
                seconds = time.seconds
            }
        }
    }
}
#endif
