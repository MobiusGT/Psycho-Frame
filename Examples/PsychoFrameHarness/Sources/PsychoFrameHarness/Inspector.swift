import PsychoFrame
import SwiftUI

/// Floating glass inspector (Command-I). One grouped form per tab.
struct Inspector: View {
    @Bindable var session: Session

    var body: some View {
        VStack(spacing: 0) {
            Picker("Workbench", selection: $session.workbench) {
                ForEach(Workbench.allCases, id: \.self) { item in
                    Label(item.rawValue, systemImage: item.icon).tag(item)
                }
            }
            .labelsHidden().pickerStyle(.segmented).labelStyle(.iconOnly)
            .padding(.horizontal, 14).padding(.top, 12)
            .hoverHelp(.workbench)
            if session.workbench == .inspect {
                inspect
            } else {
                WorkbenchPane(session: session)
                    .formStyle(.grouped)
                    .disabled(session.busy || session.loading)
            }
        }
        .controlSize(.small)
        .harnessGlass(in: .rect(cornerRadius: 20))
    }

    private var inspect: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                PillPicker(label: "Inspector section", selection: $session.tab,
                           options: InspectorTab.allCases.map { PillOption($0, $0.title, .tab($0)) })
                if session.busy || session.loading { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 4)
            Group {
                switch session.tab {
                case .picture: PicturePane(session: session, player: session.player)
                case .tracks: TracksPane(session: session, player: session.player)
                case .disc: DiscPane(session: session)
                case .telemetry: TelemetryPane(session: session)
                }
            }
            .formStyle(.grouped)
            .disabled(session.busy || session.loading)
        }
    }
}

private struct Footnote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// A labeled picker with a hover tip per option. The fixed width lines up the pickers in a section.
private struct PillRow<Value: Hashable>: View {
    let label: String
    let selection: Binding<Value>
    let options: [PillOption<Value>]

    var body: some View {
        LabeledContent(label) {
            PillPicker(label: label, selection: selection, options: options, width: 188)
        }
    }
}

// MARK: Picture and geometry

private struct PicturePane: View {
    let session: Session
    @Bindable var player: PsychoFrameController

    var body: some View {
        Form {
            Section("Decode") {
                PillRow(label: "Decoder", selection: Binding(get: { session.options.decoder }, set: { decoder in
                    var options = session.options
                    options.decoder = decoder
                    session.configure(options)
                }), options: [
                    PillOption(DecoderPolicy.automatic, "Automatic", .decoderAutomatic),
                    PillOption(DecoderPolicy.forceSoftwareRaw, "Raw Software", .decoderRaw),
                ])
                Toggle("Hardware play, raw pause", isOn: Binding(get: { session.options.decoder == .hardwarePlayRawPause }, set: { on in
                    var options = session.options
                    options.decoder = on ? .hardwarePlayRawPause : .automatic
                    session.configure(options)
                })).hoverHelp(.hybrid)
                Toggle("AV1 film grain", isOn: session.option(\.grain)).hoverHelp(.grain)
                PillRow(label: "Deinterlace", selection: Binding(get: { player.deinterlaceMode == .automatic }, set: { on in
                    if on != (player.deinterlaceMode == .automatic) { session.toggleDeinterlace() }
                }), options: [
                    PillOption(false, "Off", .deinterlaceOff),
                    PillOption(true, "Automatic", .deinterlaceAutomatic),
                ])
                .disabled(!session.loaded || session.rawDecode)
                if session.rawDecode {
                    Footnote("Raw software decode keeps both fields and native YCbCr samples, so deinterlacing is off.")
                }
            }
            Section("Display") {
                PillRow(label: "HDR", selection: $player.hdrOutputEnabled, options: [
                    PillOption(true, "On", .hdrOn),
                    PillOption(false, "Off", .hdrOff),
                ])
                if session.loaded {
                    Footnote(Self.hdrStatus(player.hdrOutputMode))
                }
            }
            Section("Geometry") {
                PillRow(label: "Crop", selection: $player.viewportDisplayPolicy.cropMode, options: [
                    PillOption(CropMode.containerCrop, "Container Crop", .cropContainer),
                    PillOption(CropMode.rawCoded, "Raw Coded", .cropRaw),
                ])
                PillRow(label: "Aspect", selection: $player.viewportDisplayPolicy.aspectMode, options: [
                    PillOption(AspectMode.displayDAR, "Display DAR", .aspectDisplay),
                    PillOption(AspectMode.storagePAR, "Storage PAR", .aspectStorage),
                ])
                PillRow(label: "Scaling", selection: $player.viewportDisplayPolicy.scalingFilter, options: [
                    PillOption(ScalingFilter.linear, "Linear", .scalingLinear),
                    PillOption(ScalingFilter.nearest, "Nearest", .scalingNearest),
                ])
            }
            Section {
                LabeledContent("Zoom") {
                    HStack(spacing: 8) {
                        Slider(value: Binding(get: { player.viewportTransform.zoom }, set: {
                            player.viewportTransform = session.stageZoom.zoomed(player.viewportTransform, to: $0)
                        }), in: 1...Session.maxZoom, step: Session.zoomStep)
                        Text("\(Int((player.viewportTransform.zoom * 100).rounded()))%")
                            .monospacedDigit()
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                .hoverHelp(.zoom)
                panSlider("Pan X", horizontal: true, value: $player.viewportTransform.pan.x).hoverHelp(.panX)
                panSlider("Pan Y", horizontal: false, value: $player.viewportTransform.pan.y).hoverHelp(.panY)
            } header: {
                HStack {
                    Text("Zoom")
                    Spacer()
                    Button("Reset") { session.resetZoom() }
                        .buttonStyle(.link)
                        .disabled(player.viewportTransform == .identity)
                        .hoverHelp(.zoomReset)
                }
            }
            if session.loaded && !session.mock { HDRDetails(session: session) }
            ColorSection(player: player)
                .disabled(!session.loaded)
        }
    }

    @ViewBuilder private func panSlider(_ label: String, horizontal: Bool, value: Binding<CGFloat>) -> some View {
        if let range = session.stageZoom.sliderRange(horizontal: horizontal, zoom: player.viewportTransform.zoom) {
            Slider(value: value, in: range) { Text(label) }
        } else {
            LabeledContent(label, value: "Centered").foregroundStyle(.secondary)
        }
    }

    private static func hdrStatus(_ mode: HDROutputMode) -> String {
        switch mode {
        case .standardDynamicRange: "SDR video. The HDR setting has no effect on it."
        case .extendedDynamicRange: "HDR video shown with EDR headroom on HDR displays."
        case .toneMappedToSDR: "HDR video tone-mapped to SDR."
        }
    }
}

/// Per-field VUI overrides. Each field falls back to the stream's own tag while it is Auto.
private struct ColorSection: View {
    @Bindable var player: PsychoFrameController

    var body: some View {
        Section {
            PillRow(label: "Primaries", selection: field(\.primaries), options: [
                PillOption(ColorOverride.Primaries?.none, "Auto", .primariesAuto),
                PillOption(ColorOverride.Primaries.smpte170m, "601", .primaries601),
                PillOption(ColorOverride.Primaries.bt709, "709", .primaries709),
                PillOption(ColorOverride.Primaries.bt2020, "2020", .primaries2020),
            ])
            PillRow(label: "Matrix", selection: field(\.matrix), options: [
                PillOption(ColorOverride.Matrix?.none, "Auto", .matrixAuto),
                PillOption(ColorOverride.Matrix.bt601, "601", .matrix601),
                PillOption(ColorOverride.Matrix.bt709, "709", .matrix709),
                PillOption(ColorOverride.Matrix.bt2020, "2020", .matrix2020),
            ])
            PillRow(label: "Transfer", selection: field(\.transfer), options: [
                PillOption(ColorOverride.Transfer?.none, "Auto", .transferAuto),
                PillOption(ColorOverride.Transfer.bt709, "709", .transfer709),
                PillOption(ColorOverride.Transfer.pq, "PQ", .transferPQ),
                PillOption(ColorOverride.Transfer.hlg, "HLG", .transferHLG),
            ])
            PillRow(label: "Range", selection: field(\.range), options: [
                PillOption(ColorMetadata.Range?.none, "Auto", .rangeAuto),
                PillOption(ColorMetadata.Range.limited, "Limited", .rangeLimited),
                PillOption(ColorMetadata.Range.full, "Full", .rangeFull),
            ])
            Picker("Chroma siting", selection: field(\.chromaLocation)) {
                Text("Auto").tag(ChromaLocation?.none)
                ForEach([ChromaLocation.left, .center, .topLeft, .top, .bottomLeft, .bottom], id: \.self) {
                    Text($0.rawValue).tag(Optional($0))
                }
            }.hoverHelp(.chroma)
            Picker("Field order", selection: field(\.fieldOrder)) {
                Text("Auto").tag(VideoFieldOrder?.none)
                ForEach([VideoFieldOrder.progressive, .topCodedFirst, .bottomCodedFirst, .topDisplayedFirst, .bottomDisplayedFirst], id: \.self) {
                    Text($0.rawValue).tag(Optional($0))
                }
            }.hoverHelp(.fields)
            Footnote("Overrides change only how frames are converted for display. Nothing is re-encoded.")
        } header: {
            HStack {
                Text("Color")
                Spacer()
                Button("Reset") { player.colorOverride = nil }
                    .buttonStyle(.link)
                    .disabled(player.colorOverride == nil)
                    .hoverHelp(.colorReset)
            }
        }
    }

    private func field<Field: Hashable>(_ key: WritableKeyPath<ColorOverride, Field?>) -> Binding<Field?> {
        Binding(get: { player.colorOverride?[keyPath: key] ?? nil }, set: { value in
            var override = player.colorOverride ?? ColorOverride()
            override[keyPath: key] = value
            player.colorOverride = override.isEmpty ? nil : override
        })
    }
}

// MARK: Tracks and subtitles

private struct TracksPane: View {
    @Bindable var session: Session
    let player: PsychoFrameController

    var body: some View {
        let slot = player.activeLiveASSSlot
        Form {
            Section("Audio") {
                Picker("Track", selection: Binding(get: { player.tracks?.selectedAudio }, set: { id in
                    session.perform { try await player.selectAudioTrack(id) }
                })) {
                    Text(player.externalAudioSource == nil ? "Off" : "External").tag(Int?.none)
                    ForEach(player.tracks?.audio ?? []) { track in
                        Text("#\(track.id)  \(track.language ?? "und")  \(track.codec)").tag(Optional(track.id))
                    }
                }
                .hoverHelp(.audioTrack)
                LabeledContent("External") {
                    if let external = player.externalAudioSource {
                        Button("Detach") { session.perform { try await player.attachExternalAudio(nil) } }
                            .hoverHelp(.detachAudio(external.url.lastPathComponent))
                    } else {
                        Button("Attach…") { session.choose(.audio) }
                            .hoverHelp(.attachAudio)
                    }
                }
                Toggle("60 ms step audio", isOn: option(\.stepAudio))
                    .hoverHelp(.stepAudio)
                if let peak = session.burstPeak {
                    LabeledContent("Last burst peak", value: peak, format: .percent.precision(.fractionLength(1)))
                        .hoverHelp(.burstPeak)
                }
                Toggle("Timeline waveform", isOn: option(\.waveform))
                    .hoverHelp(.waveform)
                Footnote("The waveform decodes the active audio track in the background.")
            }
            Section("Embedded Subtitles") {
                Picker("Track", selection: Binding(get: { player.selectedSubtitleTrackID }, set: { id in
                    session.perform { try await player.selectSubtitleTrack(id) }
                })) {
                    Text("Off").tag(Int?.none)
                    ForEach(player.tracks?.subtitles ?? []) { track in
                        if case .embedded(let id) = track.id {
                            Text("#\(id)  \(track.language ?? "und")  \(track.codec ?? "")").tag(Optional(id))
                        }
                    }
                }
                .hoverHelp(.subtitleTrack)
                Toggle("Show embedded", isOn: Binding(get: { player.embeddedSubtitlesVisible }, set: { visible in
                    session.background { await player.setSubtitleVisibility(embedded: visible, liveOverride: player.liveASSOverrideVisible) }
                }))
                .hoverHelp(.showEmbedded)
            }
            Section("Live ASS A/B") {
                Toggle("Show live ASS", isOn: Binding(get: { player.liveASSOverrideVisible }, set: { visible in
                    session.background { await player.setSubtitleVisibility(embedded: player.embeddedSubtitlesVisible, liveOverride: visible) }
                }))
                .hoverHelp(.showLiveASS)
                PillRow(label: "Active slot", selection: Binding(get: { slot }, set: { selection in
                    session.background { await player.setActiveLiveASSSlot(selection) }
                }), options: [
                    PillOption(LiveASSSlot.primary, "A  Primary", .slotPrimary),
                    PillOption(LiveASSSlot.secondary, "B  Secondary", .slotSecondary),
                ])
                LabeledContent("Installed", value: session.slotSources[slot] ?? (session.installed[slot] == nil ? "Empty" : "Edited script"))
                    .hoverHelp(.installedScript)
                TextEditor(text: Binding(get: { session.scripts[slot] ?? "" }, set: { session.scripts[slot] = $0 }))
                    .font(.caption.monospaced())
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.black.opacity(0.3), in: .rect(cornerRadius: 8))
                    .frame(height: 170)
                    .accessibilityLabel("ASS script for the active slot")
                HStack {
                    Button("Apply") { session.applyScript(slot) }
                        .hoverHelp(.applyScript)
                    Button("Remove") { session.removeScript(slot) }
                        .disabled(session.installed[slot] == nil)
                        .hoverHelp(.removeScript)
                    Spacer()
                    Button("Load File…") { session.choose(.subtitle) }
                        .hoverHelp(.loadSubtitle)
                }
                .disabled(!session.loaded || session.mock)
            }
            Section("Fonts") {
                if session.fonts.isEmpty {
                    Footnote("Fonts register into this player's own libass library, beside MKV attachments.")
                } else {
                    ForEach(session.fonts, id: \.self) { Text($0.lastPathComponent).lineLimit(1).truncationMode(.middle) }
                }
                HStack {
                    Button("Add Fonts…") { session.choose(.fonts) }
                        .hoverHelp(.loadFonts)
                    Button("Clear") { session.clearFonts() }
                        .disabled(session.fonts.isEmpty)
                        .hoverHelp(.clearFonts)
                }
                .disabled(session.mock)
            }
            Section("Overlays") {
                Toggle("Safe areas", isOn: $session.guides)
                    .hoverHelp(.safeAreas)
                Toggle("Subtitle bounds", isOn: $session.boxes)
                    .hoverHelp(.subtitleBounds)
                Footnote("93% action-safe (white) and 90% title-safe (cyan). Overlapping subtitle boxes turn red. G toggles both.")
            }
        }
    }

    private func option(_ key: WritableKeyPath<EngineOptions, Bool>) -> Binding<Bool> {
        Binding(get: { session.options[keyPath: key] }, set: { value in
            var options = session.options
            options[keyPath: key] = value
            session.configure(options)
        })
    }
}

// MARK: Disc

/// The open DVD title or Blu-ray playlist, with chapters and lossless export.
private struct DiscPane: View {
    let session: Session

    var body: some View {
        if let catalog = session.catalog, let title = session.currentTitle {
            DVDBrowser(session: session, catalog: catalog, title: title)
        } else if let playlist = session.currentPlaylist {
            BDMVBrowser(session: session, playlist: playlist)
        } else {
            ContentUnavailableView {
                Label("No Disc Loaded", systemImage: "opticaldisc")
            } description: {
                Text("Open a DVD (VIDEO_TS folder, disc image or IFO, BUP and VOB files) or a decrypted Blu-ray "
                     + "(disc folder, BDMV folder or .mpls playlist) to browse titles or playlists, angles and chapters.")
            } actions: {
                Button("Open Disc…") { session.choose(.disc) }
                    .hoverHelp(.openDisc)
            }
            .frame(maxHeight: .infinity)
        }
    }
}

private struct DVDBrowser: View {
    let session: Session
    let catalog: DVDCatalog
    let title: DVDTitleInfo

    var body: some View {
        Form {
            Section("Disc") {
                LabeledContent("Volume", value: catalog.volumeIdentifier ?? "Untitled")
                LabeledContent("Titles", value: "\(catalog.titles.count(where: { !$0.isStub })) playable of \(catalog.titles.count)")
                LabeledContent("libdvdcss", value: catalog.dvdCSSAvailable ? "Available" : "Not installed")
                    .hoverHelp(.dvdCSS)
            }
            Section("Title") {
                Picker("Title", selection: Binding(get: { title.id }, set: { session.selectTitle($0) })) {
                    ForEach(catalog.titles) { item in
                        Text("Title \(item.id)  ·  \(ClockLabel.short(item.duration.milliseconds / 1_000))")
                            .tag(item.id)
                            .disabled(item.isStub)
                    }
                }
                .hoverHelp(.dvdTitle)
                Picker("Angle", selection: Binding(get: { session.angle }, set: { session.selectAngle($0) })) {
                    ForEach(1...max(1, title.angleCount), id: \.self) { Text("Angle \($0)").tag($0) }
                }
                .disabled(title.angleCount < 2)
                .hoverHelp(.dvdAngle)
                LabeledContent("Video", value: "\(title.videoStandard.rawValue.uppercased())  \(Int(title.codedSize.width)) × \(Int(title.codedSize.height))  \(title.aspectRatio.num):\(title.aspectRatio.den)")
                LabeledContent("Streams", value: "\(title.audioTracks.count) audio, \(title.subtitleTracks.count) subtitle")
            }
            ChapterSection(session: session)
            DiscExportSection(
                session: session, whole: PillOption(true, "Whole Title", .exportWhole), chapterCount: title.chapters.count,
                resetKey: title.id, exportTip: .exportMKV,
                footnote: "Stream copy without re-encoding: MPEG-2 with RFF flags, every audio stream, VobSub with its palette, and chapters."
            )
        }
    }
}

private struct BDMVBrowser: View {
    let session: Session
    let playlist: BDMVPlaylistInfo

    var body: some View {
        let catalog = session.bdmvCatalog
        // A playlist opened by its .mpls can be a filtered stub, so keep it selectable here.
        let choices = (catalog?.playlists ?? []).contains(playlist) ? catalog?.playlists ?? [] : [playlist] + (catalog?.playlists ?? [])
        Form {
            Section("Disc") {
                LabeledContent("Volume", value: catalog?.rootURL.lastPathComponent ?? "Untitled")
                LabeledContent("Playlists", value: "\(choices.count) available")
            }
            Section("Playlist") {
                Picker("Playlist", selection: Binding(get: { playlist.playlistID }, set: { session.selectPlaylist($0) })) {
                    ForEach(choices) { item in
                        Text("\(item.fileName)  ·  \(ClockLabel.short(item.duration.milliseconds / 1_000))").tag(item.playlistID)
                    }
                }
                .hoverHelp(.bdmvPlaylist)
                Picker("Angle", selection: Binding(get: { session.angle }, set: { session.selectAngle($0) })) {
                    ForEach(1...max(1, playlist.angleCount), id: \.self) { Text("Angle \($0)").tag($0) }
                }
                .disabled(playlist.angleCount < 2)
                .hoverHelp(.bdmvAngle)
                if let video = playlist.videoTracks.first {
                    LabeledContent("Video", value: [video.codec.uppercased(), video.format, video.frameRate].compactMap { $0 }.joined(separator: "  "))
                }
                LabeledContent("Streams", value: "\(playlist.audioTracks.count) audio, \(playlist.subtitleTracks.count) subtitle")
                    .hoverHelp(.bdmvTracks)
            }
            Section("PlayItems") {
                ForEach(playlist.playItems) { item in
                    let clip = item.angleClipIDs.indices.contains(session.angle - 1) ? item.angleClipIDs[session.angle - 1] : item.clipID
                    let start = item.startTime.milliseconds / 1_000
                    let range = "\(ClockLabel.format(Double(item.inTime) / 45_000)) to \(ClockLabel.format(Double(item.outTime) / 45_000))"
                    Button {
                        session.seek(toSeconds: start)
                    } label: {
                        HStack {
                            Text("\(item.index + 1)  ·  \(clip).m2ts")
                            Spacer()
                            Text(ClockLabel.short(start)).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverHelp(.segment(item.index + 1, clip: clip, range: range))
                }
            }
            ChapterSection(session: session)
            DiscExportSection(
                session: session, whole: PillOption(true, "Whole Playlist", .exportWholePlaylist),
                chapterCount: playlist.chapters.count, resetKey: playlist.playlistID, exportTip: .exportBDMV,
                footnote: "Stream copy without re-encoding: the main video, every audio stream (LPCM as big-endian PCM), PGS subtitles, STN languages and playlist chapters."
            )
        }
    }
}

struct ChapterSection: View {
    let session: Session

    var body: some View {
        Section("Chapters") {
            ForEach(session.chapters) { chapter in
                Button {
                    session.seek(toSeconds: chapter.seconds)
                } label: {
                    HStack {
                        Text(chapter.title)
                        Spacer()
                        Text(ClockLabel.short(chapter.seconds)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverHelp(.chapter(chapter.id, at: ClockLabel.short(chapter.seconds)))
            }
        }
    }
}

private struct DiscExportSection: View {
    let session: Session
    let whole: PillOption<Bool>
    let chapterCount: Int
    let resetKey: Int
    let exportTip: HoverTip
    let footnote: String
    @State private var wholeRange = true
    @State private var first = 1
    @State private var last = 1

    var body: some View {
        Section("Lossless MKV Export") {
            PillRow(label: "Range", selection: $wholeRange, options: [whole, PillOption(false, "Chapters", .exportChapters)])
            if !wholeRange {
                Stepper("From chapter \(first)", value: $first, in: 1...max(1, last))
                    .hoverHelp(.exportBounds)
                Stepper("To chapter \(last)", value: $last, in: first...max(first, chapterCount))
                    .hoverHelp(.exportBounds)
            }
            if let progress = session.exportProgress {
                HStack {
                    ProgressView(value: progress)
                    Button("Cancel") { session.cancelExport() }
                        .hoverHelp(.cancelExport)
                }
            } else {
                Button("Export MKV…") { session.exportDisc(chapters: wholeRange ? nil : first...last) }
                    .hoverHelp(exportTip)
            }
            Footnote(footnote)
        }
        .onChange(of: resetKey, initial: true) {
            first = 1
            last = max(1, chapterCount)
        }
    }
}

extension ClockLabel {
    static func short(_ seconds: Double) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0).rounded())
        return String(format: "%d:%02d:%02d", total / 3_600, total / 60 % 60, total % 60)
    }
}

// MARK: Telemetry

private struct TelemetryPane: View {
    let session: Session

    var body: some View {
        let player = session.player
        TimelineView(.animation(minimumInterval: 0.25, paused: session.mock || player.mediaInfo == nil)) { _ in
            Form {
                LiveTelemetry(player: player, mock: session.mock, raw: session.rawDecode)
                InspectionTools(session: session)
                Section("Build") {
                    LabeledContent("PsychoFrame", value: PsychoFrame.version)
                        .hoverHelp(.libraryVersion)
                    LabeledContent("FFmpeg flavor", value: PsychoFrame.buildFlavor.rawValue.uppercased())
                        .hoverHelp(.ffmpegFlavor)
                }
            }
        }
    }
}

private struct LiveTelemetry: View {
    let player: PsychoFrameController
    let mock: Bool
    let raw: Bool

    var body: some View {
        let sample = mock ? Sample(raw: raw) : Sample(player)
        Section("Pipeline") {
            row("Decoder", sample.decoder, .decoderName)
            row("Path", sample.path, .decodePath)
            row("Coded size", sample.size, .codedSize)
            row("Pixel format", sample.pixelFormat, .pixelFormat)
        }
        Section("Colorimetry") {
            row("Dynamic range", sample.range, .dynamicRange)
            row("Primaries", sample.primaries, .framePrimaries)
            row("Transfer", sample.transfer, .frameTransfer)
            row("Matrix", sample.matrix, .frameMatrix)
            row("Range and depth", sample.depth, .rangeDepth)
        }
        Section("Frame") {
            row("PTS", sample.pts, .pts)
            row("Picture type", sample.pictureType, .pictureType)
            row("Field order", sample.fieldOrder, .fieldOrder)
            row("Repeat pict", sample.repeatPict, .repeatPict)
        }
        Section("Performance") {
            row("Effective rate", sample.fps, .effectiveRate)
            row("Decode time", sample.decodeTime, .decodeTime)
            row("Dropped frames", sample.drops, .droppedFrames)
            row("A/V offset", sample.sync, .avOffset)
        }
        Section("GOP Ring Buffer") {
            row("Frames", sample.ringFrames, .ringFrames)
            row("Memory", sample.ringBytes, .ringMemory)
        }
    }

    private func row(_ label: String, _ value: String, _ tip: HoverTip) -> some View {
        LabeledContent(label) {
            Text(value).monospacedDigit().textSelection(.enabled).lineLimit(1).truncationMode(.middle)
        }
        .hoverHelp(tip)
    }
}

/// One telemetry reading, formatted. Mock values feed the offscreen snapshots.
private struct Sample {
    var decoder = "-", path = "-", size = "-", pixelFormat = "-"
    var range = "-", primaries = "-", transfer = "-", matrix = "-", depth = "-"
    var pts = "-", pictureType = "-", fieldOrder = "-", repeatPict = "-"
    var fps = "-", decodeTime = "-", drops = "-", sync = "-"
    var ringFrames = "-", ringBytes = "-"

    init(raw: Bool) {
        decoder = raw ? "mpeg2video" : "h264"
        path = raw ? "Software (libavcodec)" : "Hardware (VideoToolbox)"
        size = raw ? "720 × 480" : "1920 × 1080"
        pixelFormat = raw ? "y420" : "420v"
        range = "SDR"
        primaries = raw ? "smpte170m" : "bt709"
        transfer = raw ? "smpte170m" : "bt709"
        matrix = raw ? "smpte170m" : "bt709"
        depth = "Limited, 8-bit"
        pts = "1480.000 ms"
        pictureType = raw ? "B" : "P"
        fieldOrder = raw ? "Top first" : "Progressive"
        repeatPict = raw ? "1" : "0"
        fps = "25.0 fps"
        decodeTime = "1.42 ms"
        drops = "0"
        sync = "+0.0 ms"
        ringFrames = "37 of 120"
        ringBytes = "112.4 MB of 512 MB"
    }

    @MainActor
    init(_ player: PsychoFrameController) {
        if let pipeline = player.activePipelineInfo {
            decoder = pipeline.decoderName
            path = pipeline.isHardwareAccelerated ? "Hardware (VideoToolbox)" : "Software (libavcodec)"
            size = "\(pipeline.codedSize.width) × \(pipeline.codedSize.height)"
            pixelFormat = Self.fourCC(pipeline.pixelFormat)
        }
        if let frame = player.latestFrameMetadata {
            let color = frame.color
            // FieldOrder and DynamicRange live in modules the harness does not import, so switch inline.
            range = switch color.dynamicRange {
            case .sdr: "SDR"
            case .hdr10: "HDR10 (PQ)"
            case .hlg: "HLG"
            case .dolbyVision: "Dolby Vision"
            }
            primaries = color.primaries ?? "unspecified"
            transfer = color.transferFunction ?? "unspecified"
            matrix = color.yCbCrMatrix ?? "unspecified"
            depth = "\(color.range.rawValue.capitalized), \(color.bitDepth)-bit"
            pts = String(format: "%.3f ms", frame.pts.milliseconds)
            pictureType = (frame.pictureType ?? "?") + (frame.isKeyframe ? "  (key)" : "")
            let order = switch frame.fieldOrder {
            case .progressive: "Progressive"
            case .topFirst: "Top first"
            case .bottomFirst: "Bottom first"
            }
            fieldOrder = order + (frame.interlaced ? ", interlaced" : "")
            repeatPict = frame.repeatPict.map(String.init) ?? "-"
        }
        if let metrics = player.diagnostics {
            fps = String(format: "%.1f fps", metrics.effectiveFPS)
            decodeTime = String(format: "%.2f ms", metrics.lastDecodeTimeMs)
            drops = "\(metrics.droppedFrameCount)"
            sync = String(format: "%+.1f ms", metrics.avSyncOffsetMs)
        }
        if let ring = player.gopRingBufferStats {
            ringFrames = "\(ring.frameCount) of \(ring.maxFrames)"
            ringBytes = "\(ring.byteCount.formatted(.byteCount(style: .memory))) of \(ring.maxBytes.formatted(.byteCount(style: .memory)))"
        }
    }

    static func fourCC(_ value: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) }
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }), let text = String(bytes: bytes, encoding: .ascii) else {
            return String(value)
        }
        return text
    }
}

private struct InspectionTools: View {
    let session: Session
    @State private var a = 500
    @State private var b = 2_500
    @State private var lead = 250
    @State private var loop = true
    @State private var milliseconds = 0
    @State private var subtitles = true

    var body: some View {
        let player = session.player
        Section("A-B Range") {
            LabeledContent("A, B, pre-roll (ms)") {
                HStack(spacing: 4) {
                    field("A", $a)
                    field("B", $b)
                    field("Pre-roll", $lead)
                }
            }
            .hoverHelp(.abRange)
            HStack {
                Toggle("Loop", isOn: $loop)
                    .hoverHelp(.abLoop)
                Spacer()
                Button("Play A-B") {
                    session.perform {
                        try await player.playRange(.init(startMs: Double(a), endMs: Double(b)), preRoll: .milliseconds(lead), loop: loop)
                    }
                }
                .disabled(a < 0 || b <= a || lead < 0)
                .hoverHelp(.playAB)
            }
        }
        .disabled(!session.loaded || session.mock)
        Section("Off-Clock Capture") {
            LabeledContent("Position (ms)") { field("Position", $milliseconds) }
                .hoverHelp(.capturePosition)
            HStack {
                Toggle("Include subtitles", isOn: $subtitles)
                    .hoverHelp(.captureSubtitles)
                Spacer()
                Button("Capture") {
                    session.perform {
                        session.capture = try await player.captureFrame(atMs: Double(milliseconds), includeSubtitles: subtitles)
                    }
                }
                .disabled(milliseconds < 0)
                .hoverHelp(.capture)
            }
            Footnote("Captures without moving the playback clock.")
        }
        .disabled(!session.loaded || session.mock)
        Section("Self-Test") {
            Button("Run Automated Self-Test") { session.runTests() }
                .disabled(session.testing)
                .hoverHelp(.selfTest)
            if !session.testStatus.isEmpty {
                Text(session.testStatus).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
    }

    private func field(_ label: String, _ value: Binding<Int>) -> some View {
        TextField(label, value: value, format: .number.grouping(.never))
            .labelsHidden()
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .frame(width: 58)
    }
}
