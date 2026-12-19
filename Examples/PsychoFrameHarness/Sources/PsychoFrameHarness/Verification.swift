import CoreMedia
import CoreVideo
import Foundation
import Metal
import PsychoFrame
import QuartzCore
import SwiftUI

struct Check: Encodable {
    let name: String
    let passed: Bool
    let detail: String
    var line: String { "\(passed ? "PASS" : "FAIL")  \(name)" + (detail.isEmpty ? "" : "  " + detail) }
}

struct Report: Encodable {
    let mode: String
    var checks: [Check] = []
    var passed: Bool { !checks.isEmpty && checks.allSatisfy(\.passed) }
    private enum CodingKeys: CodingKey { case mode, checks, passed, summary }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(checks, forKey: .checks)
        try container.encode(passed, forKey: .passed)
        try container.encode(summary, forKey: .summary)
    }

    var summary: String { "\(checks.filter(\.passed).count)/\(checks.count) checks passed" }
}

extension PsychoFrameConfiguration {
    static func harness(decoder: DecoderPolicy, audio: Bool = false, burst: Bool = false,
                        peaks: Bool = false, indexPackets: Bool = true,
                        options: EngineOptions = .init(), subtitlePolicy: EmbeddedSubtitlePolicy = .off) -> Self {
        var features: Set<PsychoFrameCapability> = [
            .frameTap, .gopRingBuffer, .pipelineTelemetry, .frameTelemetry,
            .inMemoryLibassHotReload, .subtitleBoundingRects, .offClockFrameCapture,
            .boundedRangePlayback, .externalAudioSync, .videoTSCatalog, .bdmvCatalog
        ]
        if options.scopes { features.insert(.videoScopes) }
        if options.indexed { features.formUnion([.clockSync, .sourceSwap, .autoAlignment]) }
        if decoder == .hardwarePlayRawPause { features.insert(.dualSourceMetalTap) }
        if indexPackets { features.insert(.packetIndex) }
        if burst { features.insert(.frameStepAudioBurst) }
        if peaks { features.insert(.exactPTSAudioPeaks) }
        return .init(enabledCapabilities: features, decoderPolicy: decoder, audioOutputEnabled: audio,
                     embeddedSubtitlePolicy: subtitlePolicy, av1FilmGrainPolicy: options.grain ? .apply : .bypass)
    }
}

@MainActor
final class Verification {
    private let progress: (Check) -> Void
    private var report: Report
    private var stage = "Setup"

    init(mode: String, progress: @escaping (Check) -> Void) {
        report = Report(mode: mode)
        self.progress = progress
    }

    func run(media: URL? = nil) async -> Report {
        let player = PsychoFrameController(configuration: .harness(
            decoder: media == nil ? .forceSoftwareRaw : .automatic, burst: media == nil, peaks: media == nil, indexPackets: media == nil
        ))
        do {
            if let media {
                try await inspect(media, player)
            } else {
                try await selfTest(player)
            }
        } catch {
            record(Check(name: stage, passed: false, detail: String(describing: error)))
        }
        await player.teardown()
        return report
    }

    private func record(_ check: Check) {
        report.checks.append(check)
        progress(check)
    }

    private func verify(_ condition: Bool, _ detail: String = "") throws {
        guard condition else { throw HarnessError(detail.isEmpty ? "Unexpected result" : detail) }
        record(Check(name: stage, passed: true, detail: detail))
    }

    private func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw HarnessError(message) }
        return value
    }

    private func waitUntil(_ ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !(await ready()) {
            guard ContinuousClock.now < deadline else { throw HarnessError("Timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func inspect(_ url: URL, _ player: PsychoFrameController) async throws {
        stage = "Local media"
        let selection = try await DVDFolderResolver.resolve([url])
        if let catalog = selection.catalog {
            stage = "DVD catalog"
            let title = try require(catalog.mainTitle, "No playable title")
            try verify(!catalog.titles.isEmpty, "\(catalog.titles.count) titles, testing #\(title.id)")
        }
        stage = "Open and inspect headers"
        let probe = try await player.load(selection)
        let video = try require(probe.videoStream, "Missing picture")
        try verify(video.video != nil, "\(probe.formatName) / \(video.codec), \(probe.audioTracks.count) audio")
        stage = "Decode"
        let first = try require(await player.currentFrameSnapshot(), "No decoded frame")
        try verify(first.width > 0 && first.height > 0, "\(first.width)×\(first.height) \(first.decoderKind)")
        let target: CMTime
        let index: VideoPacketIndex?
        if player.configuration.isEnabled(.packetIndex) {
            stage = "Synthetic packet index"
            let exact = try require(await player.waitForPacketIndex(), "Missing packet index")
            try verify(!exact.isEmpty, "\(exact.count) packets, \(exact.keyframeIndices.count) keyframes")
            index = exact
            target = exact.rationalTime(for: exact.entries[min(exact.count / 3, 25)]).cmTime
        } else {
            stage = "Container keyframes"
            try verify(player.packetIndex == nil, "\(probe.keyframeCount) initial keyframes")
            index = nil
            target = CMTime(seconds: min(1, (player.durationSeconds ?? 0) / 3), preferredTimescale: 1_000_000)
        }
        stage = "Seek"
        try await player.seek(target)
        let landed = try require(await player.currentFrameSnapshot(), "Missing seek result")
        try verify(landed.pts.cmTime.isNumeric && (target == .zero || landed.pts.rawPTS != first.pts.rawPTS), "PTS \(landed.pts.rawPTS)")
        stage = "Step"
        let next = try require(try await player.stepFrame(by: 1), "No stepped frame")
        try verify(index?.count == 1 || next.pts.rawPTS > landed.pts.rawPTS, "PTS \(next.pts.rawPTS)")
        stage = "Color and pipeline"
        let pipeline = try require(player.activePipelineInfo, "Missing pipeline")
        let color = next.effectiveColorMetadata
        try verify(color.bitDepth > 0, "\(pipeline.decoderName) \(pipeline.colorSpaceSummary)")
        stage = "Diagnostics"
        let metrics = try require(player.diagnostics, "Missing diagnostics")
        try verify(metrics.lastDecodeTimeMs.isFinite, String(format: "%.2f ms decode, %d drops, %.2f ms sync",
            metrics.lastDecodeTimeMs, metrics.droppedFrameCount, metrics.avSyncOffsetMs))
        stage = "Subtitles"
        if let track = probe.subtitleTracks.first { try await player.selectSubtitleTrack(track.streamIndex) }
        let codecs = probe.subtitleTracks.map(\.codec).joined(separator: ", ")
        try verify(probe.subtitleTracks.isEmpty || player.selectedSubtitleTrackID == probe.subtitleTracks.first?.streamIndex,
                   "\(probe.subtitleTracks.count) tracks\(codecs.isEmpty ? "" : " " + codecs), \(player.renderedSubtitleRects.count) visible boxes")
    }

    private func selfTest(_ player: PsychoFrameController) async throws {
        stage = "Synthetic media"
        let folder = URL.temporaryDirectory.appending(path: "pf-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await Fixtures.generate(in: folder)
        let file = folder.appending(path: "grid.mkv")
        let probe = try await PsychoFrameTools.probe(.file(file))
        try verify(probe.pixelCrop.left == 8 && probe.codecName == "h264")
        try workbenchChecks()
        hoverPlacement()
        try await inspect(file, player)
        try await transport(player)
        try await video(player)
        try await subtitles(player)
        try await sidecar(player, folder)
        try await timeline(player, folder)
        stage = "Lossless clip"
        let clip = MediaSource.file(folder.appending(path: "clip.mkv"))
        try await PsychoFrameTools.exportLosslessClip(from: .file(file),
            range: .init(startMs: 0, endMs: 1000), to: folder.appending(path: "clip.mkv"))
        let clipped = try await PsychoFrameTools.indexVideoPackets(clip)
        let output = try await PsychoFrameTools.probe(clip)
        let original = try require(player.packetIndex, "Missing source index")
        try verify(output.codecName == probe.codecName && clipped.count == 25
                   && clipped.entries.map(\.pts) == original.entries.prefix(25).map(\.pts), "\(clipped.count) packets")
        await player.close()
        stage = "DVD fixture"
        let disc = try await SyntheticDVDFixture()
        defer { withExtendedLifetime(disc) {} }
        try await inspect(disc.videoTSURL, player)
        stage = "DVD title playback"
        try await player.openVideoTSTitle(disc.videoTSURL, titleIndex: 1)
        await player.play()
        try await waitUntil { player.clock.currentTime.seconds > 0.08 }
        await player.pause()
        try verify(player.isSourceInterlaced && player.activePipelineInfo?.decoderName == "mpeg2video")
        await player.close()
        try await bluRay(player)
    }

    /// Tips never cover chrome: checked against the docked layout at the default and minimum sizes.
    private func hoverPlacement() {
        stage = "Hover tips clear the chrome"
        let card = CGSize(width: 300, height: 64)
        let clear = [CGSize(width: 1280, height: 800), CGSize(width: 960, height: 600)].allSatisfy { size in
            let chrome = HoverChrome(
                topBar: CGRect(x: 0, y: 0, width: size.width, height: TopBar.height),
                transportBar: CGRect(x: 24, y: size.height - 120, width: size.width - 396, height: 100),
                inspector: CGRect(x: size.width - 348, y: 40, width: 340, height: size.height - 48))
            let rects = [CGRect]()
                + [chrome.inspector.minY + 140, size.height - 60].map { y in
                    tip(card, CGRect(x: chrome.inspector.minX + 16, y: y, width: 300, height: 20), .inspector, chrome, size)
                }
                + [16, size.width - 40].map { x in tip(card, CGRect(x: x, y: 6, width: 22, height: 20), .topBar, chrome, size) }
                + [tip(card, CGRect(x: chrome.inspector.minX - 60, y: 60, width: 44, height: 22), .stage, chrome, size)]
                + [tip(card, CGRect(x: 60, y: chrome.transportBar.minY + 12, width: 400, height: 28), .transportBar, chrome, size, gap: 40)]
            return rects.allSatisfy { rect in
                [chrome.topBar, chrome.transportBar, chrome.inspector].allSatisfy { !rect.intersects($0) }
                    && rect.minX >= 8 && rect.maxX <= chrome.inspector.minX - 8
            }
        }
        record(Check(name: stage, passed: clear, detail: "inspector, top bar and transport tips at 1280x800 and 960x600"))
    }

    private func tip(_ size: CGSize, _ anchor: CGRect, _ region: HoverHelpRegion, _ chrome: HoverChrome,
                     _ bounds: CGSize, gap: CGFloat = 6) -> CGRect {
        let origin = HoverTipLayout.origin(for: size, anchor: anchor, edge: .top, gap: gap, region: region,
                                           chrome: chrome, in: bounds)
        return CGRect(origin: origin, size: size)
    }

    /// Two PlayItems on one timeline: catalog filters, then a seek and steps across the splice.
    private func bluRay(_ player: PsychoFrameController) async throws {
        stage = "BDMV catalog"
        let fixture = try await SyntheticBDMVFixture()
        defer { withExtendedLifetime(fixture) {} }
        let catalog = try await PsychoFrameTools.catalogBDMV(at: fixture.discRootURL)
        let main = try require(catalog.mainPlaylist, "No main playlist")
        try verify(catalog.playlists.map(\.playlistID) == [1, 4] && main.playItems.count == 2 && main.chapters.count == 4
                   && main.audioTracks.map(\.languageCode) == ["eng", "jpn"],
                   "\(catalog.playlists.count) playlists, main \(main.fileName) with \(main.playItems.count) PlayItems")
        stage = "BDMV playlist splice"
        let selection = try await DVDFolderResolver.resolve([fixture.discRootURL])
        try await player.load(selection)
        try await player.seek(CMTime(value: 2_875, timescale: 1_000))
        let before = try require(await player.currentFrameSnapshot(), "Missing frame before the splice")
        // The first PlayItem ends at 3.0 s, three 24 fps frames after 2.875 s.
        let after = try require(try await player.stepFrame(by: 4), "No frame after the splice")
        let back = try require(try await player.stepFrame(by: -4), "No frame back over the splice")
        try verify(abs((player.durationSeconds ?? 0) - 6) < 0.05 && after.pts.milliseconds > 3_000
                   && abs(back.pts.milliseconds - before.pts.milliseconds) < 1,
                   "\(before.pts.milliseconds) ms to \(after.pts.milliseconds) ms and back")
        await player.close()
    }

    private func transport(_ player: PsychoFrameController) async throws {
        stage = "Play and pause"
        let start = player.clock.currentTime
        await player.play()
        try await waitUntil { player.clock.currentTime > start }
        await player.pause()
        try verify(player.playbackState == .paused && player.clock.effectiveRate == 0)
        stage = "Exact seek"
        try await player.seek(CMTime(value: 1, timescale: 1))
        let frame = try require(await player.currentFrameSnapshot(), "Missing frame")
        try verify(frame.pts.milliseconds == 1000 && player.currentFrameIndex == 25, "\(frame.pts.milliseconds) ms")
        stage = "Five-frame neighborhood"
        let strip = await player.bufferedFrames(around: frame.pts, radius: 2)
        try verify(strip.map { $0.pts.milliseconds } == [920, 960, 1000, 1040, 1080])
        stage = "Cached GOP step"
        let startTime = ContinuousClock.now
        let stepped = try await player.stepFrame(by: 1)
        let elapsed = ContinuousClock.now - startTime
        let back = try await player.stepFrame(by: -1)
        try verify(stepped?.pts == strip[3].pts && back?.pts == frame.pts && elapsed < .milliseconds(5),
                   String(format: "%.3f ms forward, reverse PTS %@", Double(elapsed.components.attoseconds) / 1e15,
                          String(back?.pts.rawPTS ?? -1)))
        let interactive = Session.interactiveConfiguration()
        let interactiveAudio = interactive.audioOutputEnabled
        stage = "Interactive DVD and subtitle policies"
        try verify(!interactive.isEnabled(.packetIndex) && interactive.embeddedSubtitlePolicy == .respectDefaultFlags
                   && player.configuration.embeddedSubtitlePolicy == .off && !player.configuration.audioOutputEnabled)
        stage = "Player shortcut map"
        let left = String(KeyEquivalent.leftArrow.character)
        try verify(PlayerShortcut.bindingsAreUnique
                   && PlayerShortcut.match(characters: " ", flags: []) == .playPause
                   && PlayerShortcut.match(characters: left, flags: .shift) == .nudgeBackward
                   && PlayerShortcut.match(characters: left, flags: .option) == .previousKeyframe
                   && PlayerShortcut.match(characters: "M", flags: []) == .mute
                   && PlayerShortcut.match(characters: "m", flags: .command) == nil,
                   "\(PlayerShortcut.allCases.count) unique bindings")
        stage = "Multi-jump and audio controls"
        await player.setVolume(0.75)
        await player.setMuted(true)
        let controlsOK = interactiveAudio && abs(player.volume - 0.75) < 0.001 && player.isMuted
        await player.setMuted(false)
        await player.setVolume(1.0)
        try await player.seek(bySeconds: 0.5, exact: true)
        let jumpedMs = (await player.currentFrameSnapshot())?.pts.milliseconds ?? -1
        try await player.seekToKeyframe(direction: .backward)
        let keyframeIndex = player.currentFrameIndex ?? -1
        try await player.seek(CMTime(value: 1, timescale: 1))
        try verify(controlsOK && abs(jumpedMs - 1500) <= 45 && keyframeIndex == 25,
                   "interactive audio \(interactiveAudio), +0.5s -> \(Int(jumpedMs)) ms, prev KF #\(keyframeIndex)")
        stage = "Raw Metal YCbCr"
        let device = try require(MTLCreateSystemDefaultDevice(), "No Metal device")
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        let textures = try require(cache, "No texture cache")
        let bound = frame.pixelBuffer.withUnsafeBuffer { buffer in
            guard CVPixelBufferGetIOSurface(buffer) != nil, CVPixelBufferGetPlaneCount(buffer) == 2 else { return false }
            return [MTLPixelFormat.r8Unorm, .rg8Unorm].enumerated().allSatisfy { plane, format in
                var texture: CVMetalTexture?
                let status = CVMetalTextureCacheCreateTextureFromImage(nil, textures, buffer, nil, format,
                    CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &texture)
                return status == kCVReturnSuccess && texture.flatMap(CVMetalTextureGetTexture) != nil
            }
        }
        try verify(frame.decoderKind == .software && bound)
    }

    private func video(_ player: PsychoFrameController) async throws {
        stage = "Crop, aspect, nearest and zoom"
        let size = CGSize(width: 640, height: 360)
        player.updateViewportContainerSize(size)
        let original = player.videoContentRect
        player.viewportDisplayPolicy = .init(cropMode: .rawCoded, aspectMode: .storagePAR, scalingFilter: .nearest)
        player.viewportTransform = .init(zoom: 2, pan: .init(x: 10, y: 5))
        try verify(original.height < 360 && player.videoContentRect == CGRect(x: -310, y: -175, width: 1280, height: 720)
                   && player.viewportGeometry?.policy.scalingFilter == .nearest)
        player.viewportDisplayPolicy = .default
        player.viewportTransform = .identity
        try pinchZoom(player, in: size)
        stage = "Color override"
        player.colorOverride = .init(matrix: .bt709, range: .full)
        let frame = try require(await player.currentFrameSnapshot(), "Missing frame")
        try verify(frame.effectiveColorMetadata.range == .full && frame.effectiveColorMetadata.yCbCrMatrix == "bt709")
        player.colorOverride = nil
        try await hdrOutput(player)
    }

    /// SDR media ignores the toggle; a PQ override makes it HDR, so the toggle then picks EDR or tone mapping.
    /// Trackpad pinch math on a 1280x720 picture filling a 1280x720 stage, then on the live geometry,
    /// where the library's own clamp must leave the pinched transform unchanged.
    private func pinchZoom(_ player: PsychoFrameController, in size: CGSize) throws {
        stage = "Trackpad pinch zoom"
        let math = StageZoom(fitted: CGSize(width: 1280, height: 720), stage: CGSize(width: 1280, height: 720))
        let mid = ViewportTransform(zoom: 3, pan: CGPoint(x: 100, y: 50))
        let zoomIn = math.pinched(from: mid, magnification: 2)
        let clampsIn = zoomIn.zoom == StageZoom.maxZoom && math.pinched(from: mid, magnification: 1e9).zoom == StageZoom.maxZoom
            && abs(zoomIn.pan.x - 400.0 / 3) < 1e-9 && abs(zoomIn.pan.y - 200.0 / 3) < 1e-9
        let panned = ViewportTransform(zoom: 2, pan: CGPoint(x: 300, y: 100))
        let clampsOut = [0.25, 0.5, 0.502].allSatisfy { math.pinched(from: panned, magnification: $0) == .identity }
        let corner = ViewportTransform(zoom: 4, pan: CGPoint(x: 1920, y: -1080))
        let midRange = math.pinched(from: corner, magnification: 0.375) == ViewportTransform(zoom: 1.5, pan: CGPoint(x: 320, y: -180))
            && math.pinched(from: .init(zoom: 4, pan: CGPoint(x: 400, y: 200)), magnification: 0.5)
                == ViewportTransform(zoom: 2, pan: CGPoint(x: 200, y: 100))
        // A slow pinch out from the corner: the pan shrinks every tick, stays inside the limit and recenters.
        let ticks = stride(from: 20, through: 5, by: -1).map { math.pinched(from: corner, magnification: Double($0) / 20) }
        let smooth = zip(ticks, ticks.dropFirst()).allSatisfy { abs($1.pan.x) <= abs($0.pan.x) && abs($1.pan.y) <= abs($0.pan.y) }
            && ticks.allSatisfy { tick in
                let limit = math.panLimit(at: tick.zoom)
                return abs(tick.pan.x) <= limit.width && abs(tick.pan.y) <= limit.height
            }
            && ticks.last == .identity
        let guarded = [Double.nan, .infinity, -.infinity, 0, -1].allSatisfy { math.pinched(from: mid, magnification: $0) == mid }
        let base = try require(player.viewportGeometry?.baseContentRect(in: size), "Missing viewport geometry")
        let live = StageZoom(fitted: base.size, stage: size)
            .pinched(from: .init(zoom: 4, pan: CGPoint(x: 1e6, y: -1e6)), magnification: 0.375)
        player.viewportTransform = live
        let parity = live.zoom == 1.5 && live.pan.x > 0 && player.viewportGeometry?.clampedTransform(in: size) == live
        player.viewportTransform = .identity
        let failed = [("400% clamp", clampsIn), ("100% clamp and recenter", clampsOut), ("150% pan clamp", midRange),
                      ("smooth unzoom", smooth), ("invalid magnification", guarded), ("library clamp parity", parity)]
            .filter { !$0.1 }.map(\.0)
        try verify(failed.isEmpty, failed.isEmpty
                   ? "400% and 100% clamps, pan 320, -180 at 150%, \(ticks.count) unzoom ticks, 5 invalid inputs"
                   : "Failed: " + failed.joined(separator: ", "))
    }

    private func workbenchChecks() throws {
        stage = "Pan slider bounds and stage resize"
        let fit = CGSize(width: 400, height: 200)
        let zoom = StageZoom(fitted: fit, stage: CGSize(width: 400, height: 400))
        try verify(zoom.sliderRange(horizontal: true, zoom: 2) == -200...200
                   && zoom.sliderRange(horizontal: false, zoom: 2) == nil
                   && zoom.clampedPan(CGPoint(x: -500, y: 80), at: 2) == CGPoint(x: -200, y: 0))
        stage = "Indexed workbench and scope gates"
        let config = Session.interactiveConfiguration(.init(scopes: true, indexed: true, grain: false))
        try verify(config.isEnabled(.videoScopes) && config.isEnabled(.packetIndex) && config.isEnabled(.clockSync)
                   && config.av1FilmGrainPolicy == .bypass && !Session.interactiveConfiguration().isEnabled(.videoScopes))
        stage = "Frame ordinal, SMPTE and wipe mapping"
        try verify(JumpSheet.ordinal("42", rate: .fps25) == 42 && JumpSheet.ordinal("00:00:02:01", rate: .fps25) == 51
                   && JumpSheet.ordinal("-1", rate: .fps25) == nil && ComparisonState.divider(900, width: 400) == 1
                   && PlayerShortcut.match(characters: "j", flags: []) == .jump)
    }

    private func hdrOutput(_ player: PsychoFrameController) async throws {
        stage = "HDR output toggle"
        let shown = try require(await player.currentFrameSnapshot(), "Missing frame")
        player.hdrOutputEnabled = false
        let sdrUnchanged = player.hdrOutputMode == .standardDynamicRange && !player.subtitleDynamicRangePolicy.isVideoHDR
        player.colorOverride = .init(transfer: .pq)
        let toneMapped = player.hdrOutputMode == .toneMappedToSDR && !player.subtitleDynamicRangePolicy.isVideoHDR
        player.hdrOutputEnabled = true
        let extended = player.hdrOutputMode == .extendedDynamicRange && player.subtitleDynamicRangePolicy.isVideoHDR
        player.colorOverride = nil
        let layer = CALayer()
        HDROutputLayerPolicy(hdrOutputEnabled: false).apply(to: layer)
        let off = layer.preferredDynamicRange == .standard && layer.toneMapMode == .ifSupported
        HDROutputLayerPolicy(hdrOutputEnabled: true).apply(to: layer)
        let on = layer.preferredDynamicRange == .high && layer.toneMapMode == .automatic
        let kept = await player.currentFrameSnapshot()
        try verify(sdrUnchanged && toneMapped && extended && off && on && kept?.pts == shown.pts,
                   "SDR unchanged; PQ override: off tone-maps, on uses EDR")
    }

    private func subtitles(_ player: PsychoFrameController) async throws {
        stage = "ASS A/B collision"
        try await player.setLiveASSOverride(Fixtures.script(["Baseline"]))
        let collision = Fixtures.script([#"{\an5\pos(320,180)}First cue"#, #"{\an5\pos(325,185)}Second cue"#])
        try await player.setLiveASSOverride(collision, slot: .secondary)
        let count = player.renderedSubtitleRects.count
        await player.setActiveLiveASSSlot(.secondary)
        let boxes = player.renderedSubtitleRects
        try verify(count == 1 && boxes.count == 2 && boxes[0].videoRect.intersects(boxes[1].videoRect))
        await player.setActiveLiveASSSlot(.primary)
        stage = "Off-clock subtitle capture"
        let time = player.clock.currentTime
        let clean = try await player.captureFrame(atMs: 500)
        let composite = try await player.captureFrame(atMs: 500, includeSubtitles: true)
        let pixels = try require(composite.dataProvider?.data, "Missing image data")
        let plain = try require(clean.dataProvider?.data, "Missing image data")
        try verify(player.activeLiveASSSlot == .primary && player.renderedSubtitleRects.count == 1
                   && player.clock.currentTime == time && composite.width == clean.width && !CFEqual(pixels, plain))
    }

    private func sidecar(_ player: PsychoFrameController, _ folder: URL) async throws {
        stage = "Sidecar SRT and WebVTT import"
        let srt = folder.appending(path: "cue.srt")
        let vtt = folder.appending(path: "cue.vtt")
        try Data("1\n00:00:00,000 --> 00:00:05,000\nSidecar cue\n".utf8).write(to: srt)
        try Data("WEBVTT\n\n00:00.000 --> 00:05.000\nWeb cue\n".utf8).write(to: vtt)
        let script = try await SidecarSubtitle.assScript(from: srt)
        let web = try await SidecarSubtitle.assScript(from: vtt)
        try await player.setLiveASSOverride(script, slot: .secondary)
        await player.setActiveLiveASSSlot(.secondary)
        let boxes = player.renderedSubtitleRects.count
        await player.setActiveLiveASSSlot(.primary)
        try verify(script.contains("Dialogue: 0,0:00:00.00,0:00:05.00,") && script.contains("Sidecar cue")
                   && web.contains("Web cue") && boxes == 1, "\(boxes) rendered box")
    }

    private func timeline(_ player: PsychoFrameController, _ folder: URL) async throws {
        stage = "Bounded A-B loop with pre-roll"
        try await player.playRange(.init(startMs: 500, endMs: 800), preRoll: .milliseconds(100), loop: true)
        let generation = await player.clock.generation
        let start = player.clock.currentTime.seconds
        try await waitUntil { await player.clock.generation > generation && player.clock.currentTime.seconds < 0.6 }
        await player.pause()
        try verify(start >= 0.39 && start < 0.5 && player.clock.currentTime.seconds < 0.8)
        stage = "External audio sync"
        let external = ExternalAudioSource(url: folder.appending(path: "tone.mka"), offsetPTS: .init(milliseconds: 125))
        try await player.attachExternalAudio(external)
        try await waitUntil { player.audioPeaks?.trackIndex == 0 }
        try await player.seek(.zero)
        var burst: FrameStepAudioBurst?
        player.setFrameStepAudioBurstHandler { burst = $0 }
        _ = try await player.stepFrame(by: 1)
        let delayed = burst?.samples.allSatisfy { $0 == 0 } == true
        _ = try await player.stepFrame(by: 4)
        player.setFrameStepAudioBurstHandler(nil)
        try verify(player.externalAudioSource == external && delayed && burst?.duration == .milliseconds(60)
                   && burst?.samples.contains { $0 != 0 } == true)
        stage = "Active waveform peaks"
        let peaks = try require(player.audioPeaks, "Missing peaks")
        try verify(peaks.trackIndex == 0 && peaks.sampleRate == 48000 && peaks.buckets.contains { $0.rms > 0 })
    }
}
