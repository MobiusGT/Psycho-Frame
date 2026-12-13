import CoreMedia
import PsychoFrame
import SwiftUI

@MainActor @Observable
final class Session {
    var player: PsychoFrameController
    private var selection: ResolvedMediaSelection?
    var source: MediaSource? { selection?.source }
    var titles: [DVDTitleInfo] { selection?.catalog?.titles ?? [] }
    private var loadTask: Task<Void, Never>?
    var loading: Bool { loadTask != nil }
    var acceptsMedia: Bool { !busy && !testing }
    var guides = true
    var boxes = true
    var scripts: [LiveASSSlot: String] = [.primary: Fixtures.script(["Primary"]), .secondary: Fixtures.script(["Alternate"])]
    var installed: [LiveASSSlot: String] = [:]
    var error: String?
    var busy = false
    var capture: CGImage?
    var testStatus = ""
    var testing = false
    var burstPeak: Float?
    let mock: Bool
    @ObservationIgnored private var transportTask: Task<Void, Never>?

    static func interactiveConfiguration(
        decoder: DecoderPolicy = .automatic,
        burst: Bool = false
    ) -> PsychoFrameConfiguration {
        .harness(decoder: decoder, audio: true, burst: burst, indexPackets: false,
                 subtitlePolicy: .respectDefaultFlags)
    }

    init(mock: Bool = false, inspecting: Bool = false) {
        self.mock = mock
        let decoder: DecoderPolicy = inspecting ? .forceSoftwareRaw : .automatic
        let config: PsychoFrameConfiguration = mock
            ? .harness(decoder: decoder, audio: false)
            : Self.interactiveConfiguration(decoder: decoder)
        player = PsychoFrameController(configuration: config)
        if inspecting {
            player.viewportDisplayPolicy = .init(cropMode: .rawCoded, aspectMode: .storagePAR, scalingFilter: .nearest)
            player.viewportTransform = .init(zoom: 2)
            guides = false
        }
    }

    var loaded: Bool { mock || player.mediaInfo != nil }
    var filename: String {
        if mock { return "Twilight Study.mkv" }
        switch source {
        case .file(let url): return url.lastPathComponent
        case .dvdTitle(_, let id, _): return "VIDEO_TS  /  Title \(id)"
        case nil: return "Psycho Frame"
        }
    }

    func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard acceptsMedia, !loading else { return }
        transportTask?.cancel()
        transportTask = nil
        busy = true
        Task {
            defer { busy = false }
            do { try await action() } catch { self.error = String(describing: error) }
        }
    }

    private func runTransport(_ action: @escaping @MainActor () async throws -> Void) {
        guard !mock, loaded, acceptsMedia, !loading else { return }
        transportTask?.cancel()
        transportTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await action()
            } catch is CancellationError {
                // Superseded by a newer transport action.
            } catch {
                self.error = String(describing: error)
            }
        }
    }

    func togglePlayPause() {
        runTransport {
            if self.player.playbackState == .playing {
                await self.player.pause()
            } else {
                await self.player.play()
            }
        }
    }

    func stepFrames(_ delta: Int) {
        runTransport {
            _ = try await self.player.stepFrame(by: delta)
        }
    }

    func jumpSeconds(_ delta: Double) {
        runTransport {
            try await self.player.seek(bySeconds: delta, exact: true)
        }
    }

    func jumpKeyframe(_ direction: KeyframeSearchDirection) {
        runTransport {
            try await self.player.seekToKeyframe(direction: direction)
        }
    }

    func setPlaybackRate(_ rate: Double) {
        guard !mock, loaded, acceptsMedia, !loading else { return }
        Task { [weak self] in
            await self?.player.setRate(rate)
        }
    }

    func scrub(toSeconds seconds: Double) {
        guard !mock, loaded, acceptsMedia, !loading else { return }
        transportTask?.cancel()
        transportTask = nil
        player.seekCoalesced(to: CMTime(seconds: seconds, preferredTimescale: 1_000_000), exact: false)
    }

    func commitSeek(toSeconds seconds: Double) {
        guard !mock, loaded, acceptsMedia, !loading else { return }
        transportTask?.cancel()
        transportTask = nil
        player.seekCoalesced(to: CMTime(seconds: seconds, preferredTimescale: 1_000_000), exact: true)
    }

    func choose(audio: Bool = false) {
        guard acceptsMedia, !audio || !loading else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = !audio
        panel.canChooseDirectories = !audio
        panel.prompt = audio ? "Attach Audio" : "Open"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        if audio, let url = panel.url {
            perform { try await self.player.attachExternalAudio(.init(url: url)) }
        } else {
            open(panel.urls)
        }
    }

    private func startLoad(_ action: @escaping @MainActor () async throws -> Void) {
        guard acceptsMedia else { return }
        transportTask?.cancel()
        loadTask?.cancel()
        error = nil
        loadTask = Task {
            defer { if !Task.isCancelled { loadTask = nil } }
            do {
                try Task.checkCancellation()
                try await action()
            } catch {
                if !Task.isCancelled { self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error) }
            }
        }
    }

    func close() {
        loadTask?.cancel()
        loadTask = nil
        selection = nil
        transportTask?.cancel()
        Task { [player] in await player.teardown() }
    }

    func open(_ urls: [URL]) {
        startLoad { [self] in
            let next = try await DVDFolderResolver.resolve(urls)
            try await replace(next, decoder: player.configuration.decoderPolicy,
                              burst: player.configuration.isEnabled(.frameStepAudioBurst))
        }
    }

    func selectTitle(_ title: Int) {
        guard let selection else { return }
        startLoad { [self] in
            try await replace(selection.selectingTitle(title), decoder: player.configuration.decoderPolicy,
                              burst: player.configuration.isEnabled(.frameStepAudioBurst))
        }
    }

    func configure(decoder: DecoderPolicy, burst: Bool) {
        startLoad { [self] in try await replace(selection, decoder: decoder, burst: burst) }
    }

    // Commit the replacement only after the last suspension that can fail or be cancelled.
    private func replace(_ selection: ResolvedMediaSelection?, decoder: DecoderPolicy, burst: Bool) async throws {
        try Task.checkCancellation()
        let media = selection?.source
        let previous = player
        let config: PsychoFrameConfiguration = mock
            ? .harness(decoder: decoder, burst: burst)
            : Self.interactiveConfiguration(decoder: decoder, burst: burst)
        let next = PsychoFrameController(configuration: config)
        next.viewportDisplayPolicy = previous.viewportDisplayPolicy
        next.viewportTransform = previous.viewportTransform
        next.volume = previous.volume
        next.isMuted = previous.isMuted
        do {
            if let selection {
                try await next.load(selection)
                try Task.checkCancellation()
                if media == source {
                    try await next.seek(previous.clock.currentTime)
                    if decoder == previous.configuration.decoderPolicy {
                        await next.setDeinterlaceMode(previous.deinterlaceMode)
                    }
                    next.colorOverride = previous.colorOverride
                    await next.setRate(previous.rate)
                    if let audio = previous.externalAudioSource {
                        try await next.attachExternalAudio(audio)
                    } else if previous.tracks?.selectedAudio != next.tracks?.selectedAudio {
                        try await next.selectAudioTrack(previous.tracks?.selectedAudio)
                    }
                    if previous.selectedSubtitleTrackID != next.selectedSubtitleTrackID {
                        try await next.selectSubtitleTrack(previous.selectedSubtitleTrackID)
                    }
                    for (slot, script) in installed { try await next.setLiveASSOverride(script, slot: slot) }
                    await next.setActiveLiveASSSlot(previous.activeLiveASSSlot)
                    await next.setSubtitleVisibility(embedded: previous.embeddedSubtitlesVisible,
                                                     liveOverride: previous.liveASSOverrideVisible)
                }
            }
            try Task.checkCancellation()
        } catch {
            await next.teardown()
            throw error
        }
        burstPeak = nil
        if burst {
            next.setFrameStepAudioBurstHandler { [weak self] burst in
                self?.burstPeak = burst.samples.reduce(0) { max($0, abs($1)) }
            }
        }
        if media != source { installed.removeAll() }
        self.selection = selection
        player = next
        await previous.teardown()
    }

    func runTests() {
        guard !testing else { return }
        transportTask?.cancel()
        transportTask = nil
        testing = true
        testStatus = "Generating media..."
        Task {
            await player.pause()
            let runner = Verification(mode: "--self-test") { check in self.testStatus = check.line }
            let report = await runner.run()
            if report.passed { testStatus = report.summary }
            testing = false
        }
    }
}
