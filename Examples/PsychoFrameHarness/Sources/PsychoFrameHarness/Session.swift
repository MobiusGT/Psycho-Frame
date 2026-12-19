import AppKit
import CoreMedia
import PsychoFrame
import SwiftUI
import UniformTypeIdentifiers

/// Engine features that need a fresh controller when they change.
struct EngineOptions: Hashable {
    var decoder: DecoderPolicy = .automatic
    var scopes = false
    var indexed = false
    var grain = true
    var stepAudio = false
    /// Exact-PTS peaks decode the whole active audio track in the background, so they stay opt-in.
    var waveform = false
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case picture, tracks, disc, telemetry

    var id: Self { self }
    var title: String {
        switch self {
        case .picture: "Picture"
        case .tracks: "Tracks"
        case .disc: "Disc"
        case .telemetry: "Telemetry"
        }
    }
    var symbol: String {
        switch self {
        case .picture: "photo"
        case .tracks: "captions.bubble"
        case .disc: "opticaldisc"
        case .telemetry: "waveform.path.ecg"
        }
    }
}

struct ChapterMark: Identifiable, Hashable {
    let id: Int
    let title: String
    let seconds: Double
}

struct Flash: Equatable {
    let id = UUID()
    let text: String
    let symbol: String
}

enum OpenKind {
    case media, disc, audio, subtitle, fonts
}

@MainActor @Observable
final class Session {
    static let speeds: [Double] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2]
    static let maxZoom = StageZoom.maxZoom
    static let zoomStep = 0.25
    static let volumeStep: Float = 0.05

    var player: PsychoFrameController
    private var selection: ResolvedMediaSelection?
    private(set) var angle = 1
    private(set) var options: EngineOptions
    private(set) var fileChapters: [ChapterMark] = []
    private var loadTask: Task<Void, Never>?
    var loading: Bool { loadTask != nil }
    var acceptsMedia: Bool { !busy && !testing }
    var workbench = Workbench.inspect
    var showJump = false
    let comparison = ComparisonState()
    let cursor = ProbeCursor()
    let jobs = ToolJobs()
    var showInspector = true
    var tab = InspectorTab.picture
    var guides = false
    var boxes = false
    var scripts: [LiveASSSlot: String] = [.primary: Fixtures.script(["Primary"]), .secondary: Fixtures.script(["Alternate"])]
    var installed: [LiveASSSlot: String] = [:]
    var slotSources: [LiveASSSlot: String] = [:]
    private(set) var fonts: [URL] = []
    var error: String?
    var busy = false
    var capture: CGImage?
    var testStatus = ""
    var testing = false
    var burstPeak: Float?
    private(set) var flash: Flash?
    private(set) var exportProgress: Double?
    /// The picture area in points, reported by the stage. Pan limits depend on it.
    var stageSize = CGSize.zero {
        didSet { clampPan() }
    }

    func clampPan() {
        guard stageSize.width > 0, stageSize.height > 0 else { return }
        let old = player.viewportTransform
        let pan = stageZoom.clampedPan(old.pan, at: old.zoom)
        if pan != old.pan { player.viewportTransform.pan = pan }
    }
    let mock: Bool
    private let mockEmpty: Bool
    @ObservationIgnored private var transportTask: Task<Void, Never>?
    @ObservationIgnored private var chapterTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var flashTask: Task<Void, Never>?
    /// The transform when the current trackpad pinch began. A cancelled pinch leaves it set until
    /// the next pinch replaces it, which is harmless because only pinch ticks read it.
    @ObservationIgnored private var pinchBaseline: ViewportTransform?

    static func interactiveConfiguration(_ options: EngineOptions = .init()) -> PsychoFrameConfiguration {
        .harness(decoder: options.decoder, audio: true, burst: options.stepAudio, peaks: options.waveform,
                 indexPackets: options.indexed, options: options, subtitlePolicy: .respectDefaultFlags)
    }

    init(mock: Bool = false, inspecting: Bool = false, empty: Bool = false) {
        self.mock = mock
        mockEmpty = empty
        let initial = EngineOptions(decoder: inspecting ? .forceSoftwareRaw : .automatic)
        options = initial
        let config: PsychoFrameConfiguration = mock
            ? .harness(decoder: initial.decoder, audio: false)
            : Self.interactiveConfiguration(initial)
        player = PsychoFrameController(configuration: config)
        if inspecting {
            player.viewportDisplayPolicy = .init(cropMode: .rawCoded, aspectMode: .storagePAR, scalingFilter: .nearest)
            player.viewportTransform = .init(zoom: 2)
        }
    }

    var loaded: Bool { mock ? !mockEmpty : player.mediaInfo != nil }
    var hasVideo: Bool { mock ? !mockEmpty : player.mediaInfo?.videoStreamIndex != nil }
    var source: MediaSource? { selection?.source }
    var selectedSource: MediaSource? {
        switch source {
        case .dvdTitle(let folder, let title, _): .dvdTitle(folderURL: folder, titleIndex: title, angle: angle)
        case .bdmvPlaylist(let folder, let id, _): .bdmvPlaylist(folderURL: folder, playlistID: id, angle: angle)
        default: source
        }
    }
    var catalog: DVDCatalog? { selection?.catalog }
    var titles: [DVDTitleInfo] { catalog?.titles ?? [] }
    var currentTitle: DVDTitleInfo? {
        guard case .dvdTitle(_, let index, _) = source else { return nil }
        return titles.first { $0.id == index }
    }
    var bdmvCatalog: BDMVCatalog? { selection?.bdmvCatalog }
    var playlists: [BDMVPlaylistInfo] { bdmvCatalog?.playlists ?? [] }
    /// A playlist chosen by its `.mpls` may sit outside the filtered catalog, so the controller's copy wins.
    var currentPlaylist: BDMVPlaylistInfo? {
        guard case .bdmvPlaylist(_, let id, _) = source else { return nil }
        return playlists.first { $0.playlistID == id } ?? player.bdmvCatalog?.playlist(id)
    }
    var chapters: [ChapterMark] {
        if let currentPlaylist {
            return currentPlaylist.chapters.map {
                ChapterMark(id: $0.index, title: "Chapter \($0.index)", seconds: $0.startTime.milliseconds / 1_000)
            }
        }
        guard let currentTitle else { return fileChapters }
        return currentTitle.chapters.map { ChapterMark(id: $0.index, title: "Chapter \($0.index)", seconds: $0.startTime.milliseconds / 1_000) }
    }
    var exporting: Bool { exportProgress != nil }
    var overlaysVisible: Bool { guides || boxes }
    var rawDecode: Bool { options.decoder == .forceSoftwareRaw }

    var filename: String {
        if mock { return mockEmpty ? "PsychoFrame Harness" : "Twilight Study.mkv" }
        switch source {
        case .file(let url): return url.lastPathComponent
        case .dvdTitle(_, let id, _): return angle == 1 ? "VIDEO_TS  /  Title \(id)" : "VIDEO_TS  /  Title \(id)  /  Angle \(angle)"
        case .bdmvPlaylist(_, let id, _):
            let name = String(format: "BDMV  /  %05d.mpls", id)
            return angle == 1 ? name : "\(name)  /  Angle \(angle)"
        case nil: return "PsychoFrame Harness"
        }
    }

    // MARK: Work dispatch

    /// Heavier work that blocks the inspector until it finishes.
    func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard acceptsMedia, !loading else { return }
        transportTask?.cancel()
        transportTask = nil
        busy = true
        Task {
            defer { busy = false }
            do { try await action() } catch { self.error = Self.describe(error) }
        }
    }

    /// Quick toggles that should not dim the window while they settle.
    func background(_ action: @escaping @MainActor () async throws -> Void) {
        guard !mock, loaded, acceptsMedia, !loading else { return }
        Task {
            do { try await action() } catch { self.error = Self.describe(error) }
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
                self.error = Self.describe(error)
            }
        }
    }

    private static func describe(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }

    func show(_ text: String, symbol: String) {
        let next = Flash(text: text, symbol: symbol)
        flash = next
        flashTask?.cancel()
        flashTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_100))
            guard !Task.isCancelled, let self, self.flash == next else { return }
            self.flash = nil
        }
    }

    // MARK: Transport

    func togglePlayPause() {
        guard !mock, loaded else { return }
        let playing = player.playbackState == .playing
        show(playing ? "Pause" : "Play", symbol: playing ? "pause.fill" : "play.fill")
        runTransport {
            if playing { await self.player.pause() } else { await self.player.play() }
        }
    }

    func stepFrames(_ delta: Int) {
        guard loaded else { return }
        show(delta > 0 ? "+\(delta) frame" : "\(delta) frame", symbol: delta > 0 ? "forward.frame.fill" : "backward.frame.fill")
        runTransport {
            if self.comparison.follower != nil { try await self.player.stepBoth(delta: delta) }
            else { _ = try await self.player.stepFrame(by: delta) }
        }
    }

    func jumpSeconds(_ delta: Double) {
        guard loaded else { return }
        show(delta > 0 ? "+\(delta.formatted()) s" : "\(delta.formatted()) s", symbol: delta > 0 ? "goforward" : "gobackward")
        runTransport { try await self.player.seek(bySeconds: delta, exact: true) }
    }

    func jumpKeyframe(_ direction: KeyframeSearchDirection) {
        guard loaded else { return }
        let forward = direction == .forward
        show(forward ? "Next keyframe" : "Previous keyframe", symbol: forward ? "forward.end.fill" : "backward.end.fill")
        runTransport { try await self.player.seekToKeyframe(direction: direction) }
    }

    func seek(toSeconds seconds: Double) {
        runTransport {
            let time = CMTime(seconds: seconds, preferredTimescale: 1_000_000)
            if self.comparison.follower != nil { try await self.player.seekBoth(to: time, exact: false) }
            else { try await self.player.seek(to: time, exact: true) }
        }
    }

    func setPlaybackRate(_ rate: Double) {
        guard !mock, loaded, acceptsMedia, !loading else { return }
        show("Speed \(rate.formatted())×", symbol: "speedometer")
        Task { [weak self] in await self?.player.setRate(rate) }
    }

    func stepSpeed(_ direction: Int) {
        let index = Self.speeds.enumerated().min { abs($0.element - player.rate) < abs($1.element - player.rate) }?.offset ?? 3
        let next = Self.speeds[min(Self.speeds.count - 1, max(0, index + direction))]
        setPlaybackRate(next)
    }

    func adjustVolume(by delta: Float) {
        guard !mock, loaded else { return }
        let value = min(1, max(0, player.volume + delta))
        player.volume = value
        if value > 0, player.isMuted { player.isMuted = false }
        show("Volume \(Int((value * 100).rounded()))%", symbol: value == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
    }

    func toggleMute() {
        guard !mock, loaded else { return }
        player.isMuted.toggle()
        show(player.isMuted ? "Muted" : "Sound on", symbol: player.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
    }

    func toggleSubtitles() {
        guard loaded else { return }
        let visible = !(player.embeddedSubtitlesVisible || player.liveASSOverrideVisible)
        show(visible ? "Subtitles on" : "Subtitles off", symbol: visible ? "captions.bubble.fill" : "captions.bubble")
        background { await self.player.setSubtitleVisibility(embedded: visible, liveOverride: visible) }
    }

    func scrub(toSeconds seconds: Double) {
        guard !mock, loaded, acceptsMedia, !loading else { return }
        transportTask?.cancel()
        transportTask = nil
        player.seekCoalesced(to: CMTime(seconds: seconds, preferredTimescale: 1_000_000), exact: false)
    }

    func commitSeek(toSeconds seconds: Double) {
        if comparison.follower != nil { seek(toSeconds: seconds); return }
        guard !mock, loaded, acceptsMedia, !loading else { return }
        transportTask?.cancel()
        transportTask = nil
        player.seekCoalesced(to: CMTime(seconds: seconds, preferredTimescale: 1_000_000), exact: true)
    }

    // MARK: Picture

    /// Zoom and pan limits for the open video on the current stage.
    var stageZoom: StageZoom {
        StageZoom(fitted: player.viewportGeometry?.baseContentRect(in: stageSize).size ?? .zero, stage: stageSize)
    }

    func zoom(by delta: Double) {
        let current = player.viewportTransform
        let transform = stageZoom.zoomed(current, to: current.zoom + delta)
        player.viewportTransform = transform
        show("Zoom \(Int((transform.zoom * 100).rounded()))%", symbol: delta > 0 ? "plus.magnifyingglass" : "minus.magnifyingglass")
    }

    /// Stage drag: moves the picture by `delta`, never past the stage edges. Nothing pans at 100%.
    func pan(by delta: CGSize) {
        guard player.viewportTransform.zoom > 1 else { return }
        let next = stageZoom.panned(player.viewportTransform, by: delta)
        if next != player.viewportTransform { player.viewportTransform = next }
    }

    func beginPinch() {
        pinchBaseline = player.viewportTransform
    }

    /// One pinch tick. Every tick scales from the baseline, so rounding never accumulates.
    func pinch(_ magnification: Double) {
        guard let baseline = pinchBaseline else { return }
        let next = stageZoom.pinched(from: baseline, magnification: magnification)
        if next != player.viewportTransform { player.viewportTransform = next }
    }

    /// The release can carry a magnification the last tick never saw, so it is applied with the same
    /// math before the single banner for the whole gesture.
    func endPinch(_ magnification: Double) {
        guard let baseline = pinchBaseline else { return }
        pinchBaseline = nil
        let next = stageZoom.pinched(from: baseline, magnification: magnification)
        if next != player.viewportTransform { player.viewportTransform = next }
        show("Zoom \(Int((next.zoom * 100).rounded()))%",
             symbol: next.zoom < baseline.zoom ? "minus.magnifyingglass" : "plus.magnifyingglass")
    }

    func resetZoom() {
        player.viewportTransform = .identity
        show("Zoom 100%", symbol: "1.magnifyingglass")
    }

    func cycleCrop() {
        let modes = CropMode.allCases
        let next = modes[((modes.firstIndex(of: player.viewportDisplayPolicy.cropMode) ?? 0) + 1) % modes.count]
        player.viewportDisplayPolicy.cropMode = next
        show(next == .rawCoded ? "Crop: raw coded" : "Crop: container", symbol: "crop")
    }

    func toggleDeinterlace() {
        guard loaded else { return }
        guard !rawDecode else {
            show("Raw software decode keeps fields", symbol: "rectangle.split.1x2")
            return
        }
        let on = player.deinterlaceMode != .automatic
        show(on ? "Deinterlace on" : "Deinterlace off", symbol: "rectangle.split.1x2")
        background { await self.player.setDeinterlaceMode(on ? .automatic : .off) }
    }

    func toggleOverlays() {
        let visible = !overlaysVisible
        guides = visible
        boxes = visible
        show(visible ? "Safe area and subtitle bounds" : "Overlays hidden", symbol: "viewfinder")
    }

    // MARK: Opening

    func choose(_ kind: OpenKind = .media) {
        guard acceptsMedia else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        switch kind {
        case .media:
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = true
            panel.message = "Choose media, paired IFO/BUP/VOB files, a VIDEO_TS or BDMV folder, a .mpls playlist or a DVD image."
        case .disc:
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = true
            panel.allowedContentTypes = ["iso", "ifo", "bup", "vob", "mpls"].compactMap { UTType(filenameExtension: $0) }
            panel.message = "Choose a VIDEO_TS folder, a DVD image or paired IFO/BUP/VOB files, or a decrypted Blu-ray disc folder, BDMV folder or .mpls playlist."
        case .audio:
            guard loaded, !loading else { return }
            panel.prompt = "Attach Audio"
        case .subtitle:
            panel.allowedContentTypes = SidecarSubtitle.extensions.compactMap { UTType(filenameExtension: $0) }
            panel.prompt = "Load Subtitle"
            panel.message = "The file replaces the active live ASS slot. The video keeps playing."
        case .fonts:
            panel.allowsMultipleSelection = true
            panel.allowedContentTypes = [.font]
            panel.prompt = "Register Fonts"
        }
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        switch kind {
        case .media, .disc: open(panel.urls)
        case .audio:
            if let url = panel.url { perform { try await self.player.attachExternalAudio(.init(url: url)) } }
        case .subtitle:
            if let url = panel.url { importSubtitle(url) }
        case .fonts: registerFonts(panel.urls)
        }
    }

    /// Accepts any mix of media, disc parts and sidecar subtitles (drops, Open With, launch arguments).
    func open(_ urls: [URL]) {
        let subtitles = urls.filter(SidecarSubtitle.accepts)
        let media = urls.filter { !SidecarSubtitle.accepts($0) }
        guard !media.isEmpty else {
            if let subtitle = subtitles.first { importSubtitle(subtitle) }
            return
        }
        startLoad { [self] in
            let next = try await DVDFolderResolver.resolve(media)
            try await replace(next, options: options, angle: 1)
            if let subtitle = subtitles.first { try await installSubtitle(subtitle) }
        }
    }

    func importSubtitle(_ url: URL) {
        guard loaded, !mock else {
            error = "Open a video first. \(url.lastPathComponent) loads into the active live ASS slot."
            return
        }
        perform { try await self.installSubtitle(url) }
    }

    private func installSubtitle(_ url: URL) async throws {
        let slot = player.activeLiveASSSlot
        let script = try await SidecarSubtitle.assScript(from: url)
        try await player.setLiveASSOverride(script, slot: slot)
        if !player.liveASSOverrideVisible {
            await player.setSubtitleVisibility(embedded: player.embeddedSubtitlesVisible, liveOverride: true)
        }
        scripts[slot] = script
        installed[slot] = script
        slotSources[slot] = url.lastPathComponent
        show("\(url.lastPathComponent) in \(slot.rawValue) slot", symbol: "captions.bubble.fill")
    }

    func applyScript(_ slot: LiveASSSlot) {
        let text = scripts[slot]
        perform {
            try await self.player.setLiveASSOverride(text, slot: slot)
            self.installed[slot] = text
            self.slotSources[slot] = nil
        }
    }

    func removeScript(_ slot: LiveASSSlot) {
        perform {
            try await self.player.setLiveASSOverride(nil, slot: slot)
            self.installed[slot] = nil
            self.slotSources[slot] = nil
        }
    }

    func registerFonts(_ urls: [URL]) {
        guard !mock else { return }
        let added = urls.filter { !fonts.contains($0) }
        guard !added.isEmpty else { return }
        perform {
            try await self.player.registerFonts(added.map(FontSource.fileURL))
            self.fonts += added
        }
    }

    func clearFonts() {
        perform {
            await self.player.clearRegisteredFonts()
            self.fonts.removeAll()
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
                if !Task.isCancelled { self.error = Self.describe(error) }
            }
        }
    }

    func close() {
        jobs.cancel()
        comparison.detach(from: player)
        loadTask?.cancel()
        loadTask = nil
        selection = nil
        transportTask?.cancel()
        chapterTask?.cancel()
        exportTask?.cancel()
        Task { [player] in await player.teardown() }
    }

    func selectTitle(_ title: Int) {
        guard let selection else { return }
        startLoad { [self] in try await replace(selection.selectingTitle(title), options: options, angle: 1) }
    }

    func selectPlaylist(_ id: Int) {
        guard let selection, currentPlaylist?.playlistID != id else { return }
        startLoad { [self] in try await replace(selection.selectingPlaylist(id), options: options, angle: 1) }
    }

    func selectAngle(_ angle: Int) {
        guard let selection, angle != self.angle else { return }
        startLoad { [self] in try await replace(selection, options: options, angle: angle) }
    }

    /// Snapshot scenes list a disc in the Disc tab without opening a controller.
    func previewDisc(_ selection: ResolvedMediaSelection) {
        guard mock else { return }
        self.selection = selection
    }

    func option(_ key: WritableKeyPath<EngineOptions, Bool>) -> Binding<Bool> {
        Binding(get: { self.options[keyPath: key] }, set: { value in
            var next = self.options
            next[keyPath: key] = value
            self.configure(next)
        })
    }

    func jump() {
        if !options.indexed { option(\.indexed).wrappedValue = true }
        showJump = true
    }

    func configure(_ options: EngineOptions) {
        guard options != self.options else { return }
        startLoad { [self] in try await replace(selection, options: options, angle: angle) }
    }

    // Commit the replacement only after the last suspension that can fail or be cancelled.
    private func replace(_ selection: ResolvedMediaSelection?, options: EngineOptions, angle: Int) async throws {
        try Task.checkCancellation()
        let media = selection?.source
        let previous = player
        let config: PsychoFrameConfiguration = mock
            ? .harness(decoder: options.decoder, burst: options.stepAudio)
            : Self.interactiveConfiguration(options)
        let next = PsychoFrameController(configuration: config)
        next.viewportDisplayPolicy = previous.viewportDisplayPolicy
        next.viewportTransform = previous.viewportTransform
        next.hdrOutputEnabled = previous.hdrOutputEnabled
        next.volume = previous.volume
        next.isMuted = previous.isMuted
        do {
            if let selection {
                // The selection keeps angle 1, so changing angle still counts as the same media below.
                if case .dvdTitle(let folder, let title, _) = selection.source, angle != 1, let catalog = selection.catalog {
                    try await next.load(.dvdTitle(folderURL: folder, titleIndex: title, angle: angle), dvdCatalog: catalog)
                } else if case .bdmvPlaylist(let folder, let id, _) = selection.source, angle != 1,
                          let catalog = selection.bdmvCatalog {
                    try await next.load(.bdmvPlaylist(folderURL: folder, playlistID: id, angle: angle), bdmvCatalog: catalog)
                } else {
                    try await next.load(selection)
                }
                try Task.checkCancellation()
                if !fonts.isEmpty { try await next.registerFonts(fonts.map(FontSource.fileURL)) }
                if media == source {
                    try await next.seek(previous.clock.currentTime)
                    if options.decoder == previous.configuration.decoderPolicy {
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
        if options.stepAudio {
            next.setFrameStepAudioBurstHandler { [weak self] burst in
                self?.burstPeak = burst.samples.reduce(0) { max($0, abs($1)) }
            }
        }
        let changedMedia = media != source
        if changedMedia {
            installed.removeAll()
            slotSources.removeAll()
        }
        self.selection = selection
        self.angle = angle
        self.options = options
        jobs.cancel()
        if changedMedia { comparison.detach(from: previous) }
        else { comparison.relink(from: previous, to: next) }
        player = next
        await previous.teardown()
        if changedMedia { refreshChapters() }
    }

    private func refreshChapters() {
        chapterTask?.cancel()
        fileChapters = []
        guard !mock, case .file(let url)? = source else { return }
        chapterTask = Task { [weak self] in
            guard let probe = try? await PsychoFrameTools.probe(.file(url)), !Task.isCancelled else { return }
            self?.fileChapters = probe.chapters.enumerated().map { offset, chapter in
                ChapterMark(id: offset + 1, title: chapter.title ?? "Chapter \(offset + 1)", seconds: chapter.start.milliseconds / 1_000)
            }
        }
    }

    // MARK: Disc export

    /// Lossless MKV of the open DVD title or Blu-ray playlist, at the current angle.
    func exportDisc(chapters range: ClosedRange<Int>?) {
        guard !exporting else { return }
        let name: String
        let message: String
        let run: @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> Void
        let angle = angle
        if let catalog, let title = currentTitle {
            name = String(format: "Title %02d.mkv", title.id)
            message = "Lossless stream copy: MPEG-2 with RFF flags, every audio stream, VobSub and chapters."
            run = { destination, progress in
                try await PsychoFrameTools.exportDVDTitleLossless(
                    from: catalog.rootURL, titleIndex: title.id, angle: angle, chapterRange: range, to: destination, progress: progress)
            }
        } else if case .bdmvPlaylist(let folder, let id, _)? = source, currentPlaylist != nil {
            name = String(format: "Playlist %05d.mkv", id)
            message = "Lossless stream copy: the video, every audio stream (LPCM as PCM), PGS subtitles, STN languages and chapters."
            run = { destination, progress in
                try await PsychoFrameTools.exportBDMVPlaylistLossless(
                    from: folder, playlistID: id, angle: angle, chapterRange: range, to: destination, progress: progress)
            }
        } else {
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "mkv") ?? .movie]
        panel.nameFieldStringValue = name
        panel.message = message
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        exportProgress = 0
        exportTask = Task { [weak self] in
            do {
                try await run(destination) { fraction in
                    Task { @MainActor in
                        if let self, self.exportProgress != nil { self.exportProgress = fraction }
                    }
                }
                self?.show("Exported \(destination.lastPathComponent)", symbol: "checkmark.circle.fill")
            } catch is CancellationError {
                self?.show("Export cancelled", symbol: "xmark.circle")
            } catch {
                if !Task.isCancelled { self?.error = Self.describe(error) }
            }
            self?.exportTask = nil
            self?.exportProgress = nil
        }
    }

    func cancelExport() {
        // Keep the export slot occupied until the cancelled task finishes cleaning up its file.
        exportTask?.cancel()
    }

    // MARK: Self-test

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

/// Pure zoom and pan math for the stage, shared by the trackpad pinch, the picture drag and the zoom
/// shortcuts. Pan limits use the formula of `ViewportTransform.clamped`, so the stored pan is the pan
/// the viewport draws, and the inspector sliders never show an offset the picture ignores.
struct StageZoom {
    static let maxZoom = 4.0
    /// A zoom this close to 100% lands on 100%, so pinching back down recenters and hides Reset.
    static let snap = 0.005

    /// The unzoomed, aspect-fitted picture size and the stage size, in points.
    let fitted: CGSize
    let stage: CGSize

    /// Half the zoomed picture's overflow past the stage on each axis. Zero without geometry.
    func panLimit(at zoom: Double) -> CGSize {
        guard fitted.width > 0, fitted.height > 0, stage.width > 0, stage.height > 0 else { return .zero }
        return CGSize(width: max(0, (fitted.width * zoom - stage.width) / 2),
                      height: max(0, (fitted.height * zoom - stage.height) / 2))
    }

    func sliderRange(horizontal: Bool, zoom: Double) -> ClosedRange<CGFloat>? {
        let limit = panLimit(at: zoom)
        let bound = horizontal ? limit.width : limit.height
        return zoom > 1 && bound > 0 ? -bound...bound : nil
    }

    /// `pan` held inside the limit at `zoom`, and always centered at 100%.
    func clampedPan(_ pan: CGPoint, at zoom: Double) -> CGPoint {
        guard zoom > 1 else { return .zero }
        let limit = panLimit(at: zoom)
        func clamp(_ value: CGFloat, _ bound: CGFloat) -> CGFloat {
            value.isFinite ? min(bound, max(-bound, value)) : 0
        }
        return CGPoint(x: clamp(pan.x, limit.width), y: clamp(pan.y, limit.height))
    }

    /// Zooms about the stage center: the pan scales with the zoom so the centered detail stays put,
    /// then clamps to the new limit. A NaN target keeps the current zoom.
    func zoomed(_ transform: ViewportTransform, to zoom: Double) -> ViewportTransform {
        let from = transform.zoom
        var target = zoom.isNaN ? from : min(Self.maxZoom, max(1, zoom))
        if target - 1 < Self.snap { target = 1 }
        let start = clampedPan(transform.pan, at: from)
        let scale = target / from
        return ViewportTransform(zoom: target, pan: clampedPan(CGPoint(x: start.x * scale, y: start.y * scale), at: target))
    }

    /// The transform for a pinch that began at `baseline`. A magnification that is not a positive
    /// finite number keeps the baseline.
    func pinched(from baseline: ViewportTransform, magnification: Double) -> ViewportTransform {
        let factor = magnification.isFinite && magnification > 0 ? magnification : 1
        return zoomed(baseline, to: baseline.zoom * factor)
    }

    /// Moves the pan by `delta` at the current zoom, starting from the pan the viewport draws.
    func panned(_ transform: ViewportTransform, by delta: CGSize) -> ViewportTransform {
        let start = clampedPan(transform.pan, at: transform.zoom)
        let moved = CGPoint(x: start.x + delta.width, y: start.y + delta.height)
        return ViewportTransform(zoom: transform.zoom, pan: clampedPan(moved, at: transform.zoom))
    }
}
