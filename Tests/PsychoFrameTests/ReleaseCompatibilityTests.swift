import CoreMedia
import CoreVideo
import Foundation
import Metal
import PsychoFrame
import QuartzCore
import Testing

/// External-host compatibility and zero-overhead gate (intentionally omits `@testable`).
struct ReleaseCompatibilityTests {
    @Test func v020PublicAPICompatibilityAndTypeSignatures() {
        // Typed function references lock v0.2.0 signatures against accidental breaking changes.
        let exportBDMV: @Sendable (URL, Int, Int, ClosedRange<Int>?, URL, (@Sendable (Double) -> Void)?) async throws -> Void =
            PsychoFrameTools.exportBDMVPlaylistLossless
        let exportBDMVReport: @Sendable (URL, Int, Int, ClosedRange<Int>?, URL, (@Sendable (Double) -> Void)?) async throws -> BDMVRemuxReport =
            PsychoFrameTools.exportBDMVPlaylistLosslessWithReport
        let inspectBDMV: @Sendable (URL, Int, Int, ClosedRange<Int>?) async throws -> BDMVRemuxPlan =
            PsychoFrameTools.inspectBDMVPlaylistRemux
        let exportDVD: @Sendable (URL, Int, Int, ClosedRange<Int>?, URL, URL?, (@Sendable (Double) -> Void)?) async throws -> Void =
            PsychoFrameTools.exportDVDTitleLossless
        let exportClip: @Sendable (MediaSource, PlaybackRange, URL, (@Sendable (Double) -> Void)?) async throws -> Void =
            PsychoFrameTools.exportLosslessClip
        let probeMedia: (MediaSource) async throws -> MediaProbeResult = PsychoFrameTools.probe
        let indexPackets: (MediaSource) async throws -> VideoPacketIndex = PsychoFrameTools.indexVideoPackets
        let extractPeaks: (MediaSource, Int?, Int) async throws -> AudioWaveformPeaks = PsychoFrameTools.extractWaveformPeaks
        let catalogDVD: @Sendable (URL, URL?) async throws -> DVDCatalog = PsychoFrameTools.catalogDVD
        let catalogBDMV: @Sendable (URL) async throws -> BDMVCatalog = PsychoFrameTools.catalogBDMV
        let checksumPixelBuffer: (CVPixelBuffer) -> UInt64 = PsychoFrameTools.lumaChecksum(of:)
        let checksumReadOnly: (CVReadOnlyPixelBuffer) -> UInt64 = PsychoFrameTools.lumaChecksum(of:)

        _ = (
            exportBDMV, exportBDMVReport, inspectBDMV, exportDVD, exportClip,
            probeMedia, indexPackets, extractPeaks, catalogDVD, catalogBDMV,
            checksumPixelBuffer, checksumReadOnly
        )

        // Core metadata and capability aliases from v0.2.0 stay intact.
        #expect(!PsychoFrame.version.isEmpty)
        #expect(PsychoFrame.minimumMacOSVersion == "27.0")
        #expect(PsychoFrameCapability.frameTap == .zeroCopyYCbCrFrameTap)
        #expect(PsychoFrameCapability.exactPacketIndex == .packetIndex)
        #expect(PsychoFrameCapability.audioPeakTap == .exactPTSAudioPeaks)
        #expect(PsychoFrameCapability.liveASSOverride == .inMemoryLibassHotReload)
        #expect(PsychoFrameCapability.videoTSDVD == .videoTSCatalog)
        #expect(PsychoFrameCapability.bdmv == .bdmvCatalog)

        // v0.2.0 configuration initializer shape still compiles with defaults for new v0.4.0 options.
        let v020Config = PsychoFrameConfiguration(
            enabledCapabilities: [.packetIndex, .gopRingBuffer, .frameTap, .bdmv],
            decoderPolicy: .automatic,
            audioOutputEnabled: false,
            slowMotionAudioPolicy: .pitchCorrected,
            audioTimePitchPolicy: .timeDomain,
            frameStepAudioBurstDuration: .milliseconds(60),
            audioPeakBucketCount: 512,
            integratesWithSystemMediaControls: false,
            allowsPictureInPicture: false,
            gopRingBufferMaxFrames: 16,
            gopRingBufferMaxBytes: 64 * 1024 * 1024,
            viewportDisplayPolicy: .default,
            deinterlaceMode: .off,
            hdrOutputEnabled: true,
            embeddedSubtitlePolicy: .off,
            subtitleReferenceWhiteNits: 203.0,
            dvdCSSLibraryPath: nil
        )
        #expect(v020Config.isEnabled(.packetIndex))
        #expect(v020Config.isEnabled(.bdmvCatalog))
        #expect(!v020Config.isEnabled(.videoScopes))
        #expect(v020Config.resourceBudget == nil)

        // BDMVSourceProvider protocol and FolderBDMVSourceProvider conformance.
        let provider: any BDMVSourceProvider = FolderBDMVSourceProvider()
        #expect(FolderBDMVSourceProvider.stubDuration == 5 * 90_000)
        _ = provider

        // AudioWaveformPeaks and AudioPeakBucket public read surface.
        let readPeaks: (AudioWaveformPeaks) -> ([AudioPeakBucket], Int, Int, RationalTime, RationalTime) = {
            ($0.buckets, $0.trackIndex, $0.sampleRate, $0.startTime, $0.duration)
        }
        let readBucket: (AudioPeakBucket) -> (Float, Float, Float) = { ($0.min, $0.max, $0.rms) }
        _ = (readPeaks, readBucket)

        // Unqualified TimelineAlignmentOptions avoids collision with Foundation.AlignmentOptions
        // (even though the PsychoFrame namespace enum shadows module-qualified lookups).
        let alignOptions = TimelineAlignmentOptions(configuration: .default)
        #expect(!alignOptions.autoAlignmentEnabled)
        let solveWithAlias: @Sendable (
            MediaSource, MediaSource, TimelineAlignmentOptions, (@Sendable (AlignmentProgress) -> Void)?
        ) async throws -> TimelineAlignment = PsychoFrameTools.solveAlignment
        _ = solveWithAlias
    }

    @Test @MainActor func v020ControllerAndHDROutputCompatibility() {
        let leader = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        let follower = PsychoFrameController(configuration: .init(audioOutputEnabled: false))

        // HDROutputMode and HDROutputLayerPolicy v0.2.0 surface.
        #expect(HDROutputMode.allCases == [.standardDynamicRange, .extendedDynamicRange, .toneMappedToSDR])
        #expect(leader.hdrOutputEnabled == true)
        #expect(leader.hdrOutputMode == .standardDynamicRange)

        let layer = CALayer()
        let offPolicy = HDROutputLayerPolicy(hdrOutputEnabled: false)
        offPolicy.apply(to: layer)
        #expect(layer.preferredDynamicRange == .standard)
        #expect(layer.toneMapMode == .ifSupported)

        let onPolicy = HDROutputLayerPolicy(hdrOutputEnabled: true)
        onPolicy.apply(to: layer)
        #expect(layer.preferredDynamicRange == .high)
        #expect(layer.toneMapMode == .automatic)

        // PlaybackComparison v0.2.0 methods remain callable without clockSync crashing.
        leader.attachFollower(follower)
        leader.detachFollower(follower)

        // Default embedded isolation invariants.
        let defaults = PsychoFrameConfiguration.default
        #expect(defaults.enabledCapabilities.isEmpty)
        #expect(!defaults.integratesWithSystemMediaControls)
        #expect(!defaults.allowsPictureInPicture)
        #expect(defaults.deinterlaceMode == .off)
        #expect(defaults.embeddedSubtitlePolicy == .off)
        #expect(defaults.resourceBudget == nil)
        for capability in PsychoFrameCapability.allCases {
            #expect(!defaults.isEnabled(capability))
        }
    }

    @Test func disabledOffClockCapabilitiesRejectBeforeAllocationOrIO() async throws {
        let missing = URL(filePath: "/nonexistent/psycho-frame-zero-overhead-probe.mkv")
        let missingOut = URL(filePath: "/nonexistent/psycho-frame-zero-overhead-out.png")

        // .autoAlignment rejects before opening files or building FFT plans.
        let disabledAlign = TimelineAlignmentOptions(configuration: .default)
        await #expect(throws: AlignmentError.capabilityDisabled(.autoAlignment)) {
            _ = try await PsychoFrameTools.solveAlignment(
                leader: .file(missing),
                follower: .file(missing),
                options: disabledAlign
            )
        }
        let span = RationalTime(milliseconds: 0)...RationalTime(milliseconds: 1_000)
        await #expect(throws: AlignmentError.capabilityDisabled(.autoAlignment)) {
            _ = try await PsychoFrameTools.resolveAlignmentSpan(
                leader: .file(missing),
                follower: .file(missing),
                leaderRange: span,
                anchors: [],
                options: disabledAlign
            )
        }

        // .hdrStillExport rejects before rasterizing or touching disk.
        let pixelInput = try HostPixelBufferInput(
            size: VideoSize(width: 2, height: 2),
            storage: .rgba8,
            data: Data(repeating: 128, count: 16),
            bytesPerRow: 8,
            color: ColorMetadata(primaries: "bt709", transferFunction: "iec61966-2-1")
        )
        #expect(throws: StillImageError.capabilityDisabled(.hdrStillExport)) {
            _ = try PsychoFrameTools.encodeStillPNG(pixelInput, options: .init(configuration: .default))
        }
        await #expect(throws: StillImageError.capabilityDisabled(.hdrStillExport)) {
            _ = try await PsychoFrameTools.exportStillPNG(pixelInput, to: missingOut, options: .init(configuration: .default))
        }

        // .assBatchInspection rejects before reading script files or initializing libass.
        let assRequest = ASSBatchInspectionRequest(
            script: .file(missing),
            canvasSize: VideoSize(width: 640, height: 360),
            configuration: .default
        )
        await #expect(throws: ASSInspectionError.capabilityDisabled(.assBatchInspection)) {
            _ = try await PsychoFrameTools.inspectASSBatch(assRequest)
        }
        await #expect(throws: ASSInspectionError.capabilityDisabled(.assBatchInspection)) {
            for try await _ in PsychoFrameTools.inspectASS(assRequest) {}
        }
        let diffRequest = SubtitleVisualDiffRequest(
            baseline: .file(missing),
            candidate: .file(missing),
            canvasSize: VideoSize(width: 640, height: 360),
            configuration: .default
        )
        await #expect(throws: ASSInspectionError.capabilityDisabled(.assBatchInspection)) {
            _ = try await PsychoFrameTools.compareASSVisuals(diffRequest)
        }
        await #expect(throws: ASSInspectionError.capabilityDisabled(.assBatchInspection)) {
            for try await _ in PsychoFrameTools.diffASSVisuals(diffRequest) {}
        }

        // .videoScopes rejects before compiling Metal shaders or allocating GPU buffers.
        let scopeEngine = VideoScopeEngine(configuration: .default)
        await #expect(throws: TimelineError.disabled(.videoScopes)) {
            _ = try await scopeEngine.computeVideoScopes(for: pixelInput)
        }
        await #expect(throws: TimelineError.disabled(.videoScopes)) {
            _ = try await PsychoFrameTools.computeVideoScopes(for: pixelInput, configuration: .default)
        }
        if let device = MTLCreateSystemDefaultDevice() {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 2, height: 2, mipmapped: false)
            let texture = try #require(device.makeTexture(descriptor: desc))
            do {
                _ = try await scopeEngine.computeVideoScopes(for: texture, color: pixelInput.color)
                Issue.record("Expected disabled Metal videoScopes to throw")
            } catch TimelineError.disabled(.videoScopes) {}
        }
    }

    @Test @MainActor func disabledControllerCapabilitiesEnforceZeroOverhead() async throws {
        let controller = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        let missing = URL(filePath: "/nonexistent/psycho-frame-controller-gate")

        // No optional caches, indexes, telemetry, or overlays exist when disabled.
        #expect(controller.packetIndex == nil)
        #expect(controller.gopRingBufferStats == nil)
        #expect(controller.activePipelineInfo == nil)
        #expect(controller.diagnostics == nil)
        #expect(controller.audioPeaks == nil)
        #expect(controller.renderedSubtitleRects.isEmpty)
        #expect(await controller.currentFrameSnapshot() == nil)
        #expect(await controller.bufferedFrames(radius: 2).isEmpty)

        // Disc opens reject at the capability gate before touching the filesystem.
        await #expect(throws: TimelineError.disabled(.bdmvCatalog)) {
            _ = try await controller.open(.bdmvPlaylist(folderURL: missing, playlistID: 1))
        }
        let expectedDVDError: any Error = PsychoFrame.buildFlavor == .gpl
            ? TimelineError.disabled(.videoTSCatalog)
            : PsychoFrameError.dvdUnsupportedInBuildFlavor
        do {
            _ = try await controller.open(.dvdTitle(folderURL: missing, titleIndex: 1))
            Issue.record("Expected disabled DVD open to fail")
        } catch let error as TimelineError {
            #expect(PsychoFrame.buildFlavor == .gpl && error == .disabled(.videoTSCatalog))
        } catch let error as PsychoFrameError {
            #expect(PsychoFrame.buildFlavor == .lgpl && error == .dvdUnsupportedInBuildFlavor)
        } catch {
            Issue.record("Unexpected error \(error), expected \(expectedDVDError)")
        }

        // Gated controller actions fail immediately with typed TimelineError.disabled errors.
        await #expect(throws: TimelineError.disabled(.boundedRangePlayback)) {
            try await controller.playRange(.init(startMs: 0, endMs: 500))
        }
        await #expect(throws: TimelineError.disabled(.sourceSwap)) {
            _ = try await controller.swapSource(to: .file(missing))
        }
        await #expect(throws: TimelineError.disabled(.offClockFrameCapture)) {
            _ = try await controller.captureFrame(atMs: 0)
        }
        await #expect(throws: TimelineError.disabled(.externalAudioSync)) {
            try await controller.attachExternalAudio(.init(url: missing))
        }
        await #expect(throws: TimelineError.disabled(.inMemoryLibassHotReload)) {
            try await controller.setLiveASSOverride("[Script Info]\n")
        }
        await #expect(throws: TimelineError.disabled(.inMemoryLibassHotReload)) {
            try await controller.registerFonts([.fileURL(missing)])
        }
        #expect(throws: TimelineError.disabled(.backgroundKeyframeThumbnailStrip)) {
            _ = try controller.generateThumbnailStrip(count: 4, maxDimension: 120)
        }
        let scopeEngine = VideoScopeEngine(configuration: .default)
        await #expect(throws: TimelineError.disabled(.videoScopes)) {
            _ = try await controller.currentVideoScopes(using: scopeEngine)
        }
    }

    @Test func capabilityReportTracksCompiledEnabledActiveAndFlavorStates() {
        // Compiled -> Machine -> Source -> Configuration -> Active / Reduced progression.
        #expect(CapabilityReport(.videoScopes).state == .compiled)
        #expect(CapabilityReport(.videoScopes, machineAvailable: true).state == .availableOnMachine)
        #expect(CapabilityReport(.videoScopes, machineAvailable: false).state == .unavailable(reason: .missingHardwareSupport))
        #expect(CapabilityReport(.videoScopes, machineAvailable: true, sourceSupported: true).state == .supportedForSource)
        #expect(CapabilityReport(.videoScopes, machineAvailable: true, sourceSupported: false).state == .unavailable(reason: .unsupportedBySource))
        #expect(
            CapabilityReport(.videoScopes, machineAvailable: true, sourceSupported: true, configuration: .default).state
                == .unavailable(reason: .disabledByConfiguration)
        )

        let enabled = PsychoFrameConfiguration(enabledCapabilities: [.videoScopes, .videoTSCatalog])
        #expect(
            CapabilityReport(.videoScopes, machineAvailable: true, sourceSupported: true, configuration: enabled, active: false).state
                == .enabledByHost
        )
        #expect(
            CapabilityReport(.videoScopes, machineAvailable: true, sourceSupported: true, configuration: enabled, active: true).state
                == .active
        )
        #expect(
            CapabilityReport(
                .videoScopes, machineAvailable: true, sourceSupported: true,
                configuration: enabled, active: true, limitation: .rendererUnavailable
            ).state == .reducedFunctionality(reason: .rendererUnavailable)
        )

        // GPL flavor gate takes precedence when evaluating GPL-only capabilities on LGPL builds.
        #expect(
            CapabilityReport(.videoTSCatalog, buildFlavor: .lgpl, machineAvailable: true, sourceSupported: true, configuration: enabled, active: true).state
                == .unavailable(reason: .buildFlavorExcludesGPL)
        )
        #expect(
            CapabilityReport(.videoTSCatalog, buildFlavor: .gpl, machineAvailable: true, sourceSupported: true, configuration: enabled, active: true).state
                == .active
        )
        #expect(
            CapabilityReport(.bdmvCatalog, buildFlavor: .lgpl, machineAvailable: true, sourceSupported: true,
                             configuration: .init(enabledCapabilities: [.bdmvCatalog]), active: true).state
                == .active
        )
    }
}
