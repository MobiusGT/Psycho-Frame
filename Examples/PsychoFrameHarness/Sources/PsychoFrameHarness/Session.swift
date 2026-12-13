import CoreMedia
import PsychoFrame
import SwiftUI

@MainActor @Observable
final class Session {
    var player: PsychoFrameController
    var source: MediaSource?
    var titles: [DVDTitleInfo] = []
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
        .harness(decoder: decoder, audio: true, burst: burst)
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
        guard !busy, !testing else { return }
        transportTask?.cancel()
        transportTask = nil
        busy = true
        Task {
            defer { busy = false }
            do { try await action() } catch { self.error = String(describing: error) }
        }
    }

    private func runTransport(_ action: @escaping @MainActor () async throws -> Void) {
        guard !mock, loaded, !busy, !testing else { return }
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
        guard !mock, loaded, !busy, !testing else { return }
        Task { [weak self] in
            await self?.player.setRate(rate)
        }
    }

    func scrub(toSeconds seconds: Double) {
        guard !mock, loaded, !busy, !testing else { return }
        transportTask?.cancel()
        transportTask = nil
        player.seekCoalesced(to: CMTime(seconds: seconds, preferredTimescale: 1_000_000), exact: false)
    }

    func commitSeek(toSeconds seconds: Double) {
        guard !mock, loaded, !busy, !testing else { return }
        transportTask?.cancel()
        transportTask = nil
        player.seekCoalesced(to: CMTime(seconds: seconds, preferredTimescale: 1_000_000), exact: true)
    }

    func choose(audio: Bool = false) {
        guard !busy, !testing else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = !audio
        panel.prompt = audio ? "Attach Audio" : "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if audio {
            perform { try await self.player.attachExternalAudio(.init(url: url)) }
        } else {
            open(url)
        }
    }

    func open(_ url: URL, title: Int? = nil) {
        perform { [self] in
            guard url.isFileURL else { throw HarnessError("Select local media.") }
            var available: [DVDTitleInfo] = []
            var media = MediaSource.file(url)
            if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                available = try await PsychoFrameTools.catalogDVD(at: url).titles.filter { !$0.isStub }
                guard let id = title ?? available.first?.id else { throw HarnessError("No playable DVD title.") }
                media = .dvdTitle(folderURL: url, titleIndex: id)
            }
            try await replace(media, decoder: player.configuration.decoderPolicy,
                              burst: player.configuration.isEnabled(.frameStepAudioBurst))
            titles = available
        }
    }

    func configure(decoder: DecoderPolicy, burst: Bool) {
        perform { [self] in try await replace(source, decoder: decoder, burst: burst) }
    }

    // Decode and audio-burst capabilities are immutable. Prepare the replacement
    // before swapping so failed loads leave the current viewport usable.
    private func replace(_ media: MediaSource?, decoder: DecoderPolicy, burst: Bool) async throws {
        let previous = player
        let next = PsychoFrameController(configuration: .harness(
            decoder: decoder, audio: previous.configuration.audioOutputEnabled, burst: burst
        ))
        next.viewportDisplayPolicy = previous.viewportDisplayPolicy
        next.viewportTransform = previous.viewportTransform
        next.volume = previous.volume
        next.isMuted = previous.isMuted
        do {
            if let media {
                try await next.load(media)
                guard next.mediaInfo?.videoStreamIndex != nil else { throw HarnessError("No video track.") }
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
                    if let id = previous.selectedSubtitleTrackID { try await next.selectSubtitleTrack(id) }
                    for (slot, script) in installed { try await next.setLiveASSOverride(script, slot: slot) }
                    await next.setActiveLiveASSSlot(previous.activeLiveASSSlot)
                    await next.setSubtitleVisibility(embedded: previous.embeddedSubtitlesVisible,
                                                     liveOverride: previous.liveASSOverrideVisible)
                } else {
                    installed.removeAll()
                }
            }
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
        source = media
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
