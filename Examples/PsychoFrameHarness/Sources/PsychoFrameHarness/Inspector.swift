import PsychoFrame
import SwiftUI

/// Floating glass inspector (Command-I). One grouped form per tab.
struct Inspector: View {
    @Bindable var session: Session

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Inspector section", selection: $session.tab) {
                    ForEach(InspectorTab.allCases) { Text($0.title).help($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if session.busy || session.loading { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 4)
            Group {
                switch session.tab {
                case .picture: PicturePane(session: session, player: session.player)
                case .tracks: TracksPane(session: session, player: session.player)
                case .dvd: DiscPane(session: session)
                case .telemetry: TelemetryPane(session: session)
                }
            }
            .formStyle(.grouped)
            .disabled(session.busy || session.loading)
        }
        .controlSize(.small)
        .harnessGlass(in: .rect(cornerRadius: 20))
    }
}

private struct Footnote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: Picture and geometry

private struct PicturePane: View {
    let session: Session
    @Bindable var player: PsychoFrameController

    var body: some View {
        Form {
            Section("Decode") {
                Picker("Decoder", selection: Binding(get: { session.options.decoder }, set: { decoder in
                    var options = session.options
                    options.decoder = decoder
                    session.configure(options)
                })) {
                    Text("Automatic").tag(DecoderPolicy.automatic)
                    Text("Raw software").tag(DecoderPolicy.forceSoftwareRaw)
                }
                Toggle("Deinterlace", isOn: Binding(get: { player.deinterlaceMode == .automatic }, set: { on in
                    if on != (player.deinterlaceMode == .automatic) { session.toggleDeinterlace() }
                }))
                .disabled(!session.loaded || session.rawDecode)
                if session.rawDecode {
                    Footnote("Raw software decode keeps both fields and native YCbCr samples, so deinterlacing is off.")
                }
            }
            Section("Geometry") {
                Picker("Crop", selection: $player.viewportDisplayPolicy.cropMode) {
                    Text("Container crop").tag(CropMode.containerCrop)
                    Text("Raw coded").tag(CropMode.rawCoded)
                }
                Picker("Aspect", selection: $player.viewportDisplayPolicy.aspectMode) {
                    Text("Display DAR").tag(AspectMode.displayDAR)
                    Text("Storage PAR").tag(AspectMode.storagePAR)
                }
                Picker("Scaling", selection: $player.viewportDisplayPolicy.scalingFilter) {
                    Text("Linear").tag(ScalingFilter.linear)
                    Text("Nearest").tag(ScalingFilter.nearest)
                }
            }
            Section {
                LabeledContent("Zoom") {
                    HStack(spacing: 8) {
                        Slider(value: $player.viewportTransform.zoom, in: 1...Session.maxZoom, step: Session.zoomStep)
                        Text("\(Int((player.viewportTransform.zoom * 100).rounded()))%")
                            .monospacedDigit()
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                let size = player.videoContentRect.size
                Slider(value: $player.viewportTransform.pan.x, in: -max(1, size.width / 2)...max(1, size.width / 2)) {
                    Text("Pan X")
                }
                .disabled(player.viewportTransform.zoom <= 1)
                Slider(value: $player.viewportTransform.pan.y, in: -max(1, size.height / 2)...max(1, size.height / 2)) {
                    Text("Pan Y")
                }
                .disabled(player.viewportTransform.zoom <= 1)
            } header: {
                HStack {
                    Text("Zoom")
                    Spacer()
                    Button("Reset") { session.resetZoom() }
                        .buttonStyle(.link)
                        .disabled(player.viewportTransform == .identity)
                }
            }
            Section("Color") {
                Picker("Override", selection: $player.colorOverride) {
                    Text("Source").tag(ColorOverride?.none)
                    Text("BT.601 limited").tag(Optional(ColorOverride(matrix: .bt601, range: .limited)))
                    Text("BT.709 limited").tag(Optional(ColorOverride(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited)))
                    Text("BT.709 full").tag(Optional(ColorOverride(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .full)))
                    Text("BT.2020 PQ").tag(Optional(ColorOverride(primaries: .bt2020, transfer: .pq, matrix: .bt2020)))
                }
                .disabled(!session.loaded)
            }
        }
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
                LabeledContent("External") {
                    if let external = player.externalAudioSource {
                        Button("Detach") { session.perform { try await player.attachExternalAudio(nil) } }
                            .help(external.url.lastPathComponent)
                    } else {
                        Button("Attach…") { session.choose(.audio) }
                    }
                }
                Toggle("60 ms step audio", isOn: option(\.stepAudio))
                if let peak = session.burstPeak {
                    LabeledContent("Last burst peak", value: peak, format: .percent.precision(.fractionLength(1)))
                }
                Toggle("Timeline waveform", isOn: option(\.waveform))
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
                Toggle("Show embedded", isOn: Binding(get: { player.embeddedSubtitlesVisible }, set: { visible in
                    session.background { await player.setSubtitleVisibility(embedded: visible, liveOverride: player.liveASSOverrideVisible) }
                }))
            }
            Section("Live ASS A/B") {
                Toggle("Show live ASS", isOn: Binding(get: { player.liveASSOverrideVisible }, set: { visible in
                    session.background { await player.setSubtitleVisibility(embedded: player.embeddedSubtitlesVisible, liveOverride: visible) }
                }))
                Picker("Active slot", selection: Binding(get: { slot }, set: { selection in
                    session.background { await player.setActiveLiveASSSlot(selection) }
                })) {
                    Text("A  Primary").tag(LiveASSSlot.primary)
                    Text("B  Secondary").tag(LiveASSSlot.secondary)
                }
                .pickerStyle(.segmented)
                LabeledContent("Installed", value: session.slotSources[slot] ?? (session.installed[slot] == nil ? "Empty" : "Edited script"))
                TextEditor(text: Binding(get: { session.scripts[slot] ?? "" }, set: { session.scripts[slot] = $0 }))
                    .font(.caption.monospaced())
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.black.opacity(0.3), in: .rect(cornerRadius: 8))
                    .frame(height: 170)
                    .accessibilityLabel("ASS script for the active slot")
                HStack {
                    Button("Apply") { session.applyScript(slot) }
                    Button("Remove") { session.removeScript(slot) }
                        .disabled(session.installed[slot] == nil)
                    Spacer()
                    Button("Load File…") { session.choose(.subtitle) }
                        .help("Load .ass, .ssa, .srt or .vtt into the active slot. You can also drop the file on the video.")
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
                    Button("Clear") { session.clearFonts() }.disabled(session.fonts.isEmpty)
                }
                .disabled(session.mock)
            }
            Section("Overlays") {
                Toggle("Safe areas", isOn: $session.guides)
                Toggle("Subtitle bounds", isOn: $session.boxes)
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

// MARK: DVD

private struct DiscPane: View {
    let session: Session
    @State private var wholeTitle = true
    @State private var first = 1
    @State private var last = 1

    var body: some View {
        if let catalog = session.catalog, let title = session.currentTitle {
            Form {
                Section("Disc") {
                    LabeledContent("Volume", value: catalog.volumeIdentifier ?? "Untitled")
                    LabeledContent("Titles", value: "\(catalog.titles.count(where: { !$0.isStub })) playable of \(catalog.titles.count)")
                    LabeledContent("libdvdcss", value: catalog.dvdCSSAvailable ? "Available" : "Not installed")
                }
                Section("Title") {
                    Picker("Title", selection: Binding(get: { title.id }, set: { session.selectTitle($0) })) {
                        ForEach(catalog.titles) { item in
                            Text("Title \(item.id)  ·  \(Timecode.short(item.duration.milliseconds / 1_000))")
                                .tag(item.id)
                                .disabled(item.isStub)
                        }
                    }
                    Picker("Angle", selection: Binding(get: { session.angle }, set: { session.selectAngle($0) })) {
                        ForEach(1...max(1, title.angleCount), id: \.self) { Text("Angle \($0)").tag($0) }
                    }
                    .disabled(title.angleCount < 2)
                    LabeledContent("Video", value: "\(title.videoStandard.rawValue.uppercased())  \(Int(title.codedSize.width)) × \(Int(title.codedSize.height))  \(title.aspectRatio.num):\(title.aspectRatio.den)")
                    LabeledContent("Streams", value: "\(title.audioTracks.count) audio, \(title.subtitleTracks.count) subtitle")
                }
                Section("Chapters") {
                    ForEach(title.chapters) { chapter in
                        Button {
                            session.seek(toSeconds: chapter.startTime.milliseconds / 1_000)
                        } label: {
                            HStack {
                                Text("Chapter \(chapter.index)")
                                Spacer()
                                Text(Timecode.short(chapter.startTime.milliseconds / 1_000))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Seek to chapter \(chapter.index)")
                    }
                }
                Section("Lossless MKV Export") {
                    Picker("Range", selection: $wholeTitle) {
                        Text("Whole title").tag(true)
                        Text("Chapters").tag(false)
                    }
                    .pickerStyle(.segmented)
                    if !wholeTitle {
                        Stepper("From chapter \(first)", value: $first, in: 1...max(1, last))
                        Stepper("To chapter \(last)", value: $last, in: first...max(first, title.chapters.count))
                    }
                    if let progress = session.exportProgress {
                        HStack {
                            ProgressView(value: progress)
                            Button("Cancel") { session.cancelExport() }
                        }
                    } else {
                        Button("Export MKV…") { session.exportTitle(chapters: wholeTitle ? nil : first...last) }
                    }
                    Footnote("Stream copy without re-encoding: MPEG-2 with RFF flags, every audio stream, VobSub with its palette, and chapters.")
                }
            }
            .onChange(of: title.id, initial: true) {
                first = 1
                last = max(1, title.chapters.count)
            }
        } else {
            ContentUnavailableView {
                Label("No Disc Loaded", systemImage: "opticaldisc")
            } description: {
                Text("Open a VIDEO_TS folder, a UDF disc image or paired IFO, BUP and VOB files to browse titles, angles and chapters.")
            } actions: {
                Button("Open DVD Folder or ISO…") { session.choose(.disc) }
            }
            .frame(maxHeight: .infinity)
        }
    }
}

extension Timecode {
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
                    LabeledContent("FFmpeg flavor", value: PsychoFrame.buildFlavor.rawValue.uppercased())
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
            row("Decoder", sample.decoder)
            row("Path", sample.path)
            row("Coded size", sample.size)
            row("Pixel format", sample.pixelFormat)
        }
        Section("Colorimetry") {
            row("Dynamic range", sample.range)
            row("Primaries", sample.primaries)
            row("Transfer", sample.transfer)
            row("Matrix", sample.matrix)
            row("Range and depth", sample.depth)
        }
        Section("Frame") {
            row("PTS", sample.pts)
            row("Picture type", sample.pictureType)
            row("Field order", sample.fieldOrder)
            row("Repeat pict", sample.repeatPict)
        }
        Section("Performance") {
            row("Effective rate", sample.fps)
            row("Decode time", sample.decodeTime)
            row("Dropped frames", sample.drops)
            row("A/V offset", sample.sync)
        }
        Section("GOP Ring Buffer") {
            row("Frames", sample.ringFrames)
            row("Memory", sample.ringBytes)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            Text(value).monospacedDigit().textSelection(.enabled).lineLimit(1).truncationMode(.middle)
        }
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
            HStack {
                Toggle("Loop", isOn: $loop)
                Spacer()
                Button("Play A-B") {
                    session.perform {
                        try await player.playRange(.init(startMs: Double(a), endMs: Double(b)), preRoll: .milliseconds(lead), loop: loop)
                    }
                }
                .disabled(a < 0 || b <= a || lead < 0)
            }
        }
        .disabled(!session.loaded || session.mock)
        Section("Off-Clock Capture") {
            LabeledContent("Position (ms)") { field("Position", $milliseconds) }
            HStack {
                Toggle("Include subtitles", isOn: $subtitles)
                Spacer()
                Button("Capture") {
                    session.perform {
                        session.capture = try await player.captureFrame(atMs: Double(milliseconds), includeSubtitles: subtitles)
                    }
                }
                .disabled(milliseconds < 0)
            }
            Footnote("Captures without moving the playback clock.")
        }
        .disabled(!session.loaded || session.mock)
        Section("Self-Test") {
            Button("Run Automated Self-Test") { session.runTests() }
                .disabled(session.testing)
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
