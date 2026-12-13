import PsychoFrame
import SwiftUI

struct Inspector: View {
    let session: Session
    @State private var tab = "Picture"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Inspector", systemImage: "slider.horizontal.3").font(.headline)
            Picker("Inspector", selection: $tab) {
                ForEach(["Picture", "Tracks", "Tools"], id: \.self) { Text($0) }
            }.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch tab {
                    case "Tracks": TrackControls(session: session).disabled(!session.loaded)
                    case "Tools": Tools(session: session).disabled(!session.loaded)
                    default: Picture(session: session, player: session.player)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }
            Divider()
            PipelineHUD(player: session.player, mock: session.mock)
            Divider()
            Button {
                session.runTests()
            } label: {
                Label("Run Automated Self-Test", systemImage: "checkmark.circle").frame(maxWidth: .infinity)
            }
            .disabled(session.testing)
            .controlSize(.regular)
            if !session.testStatus.isEmpty {
                Text(session.testStatus).font(.caption).textSelection(.enabled)
            }
        }
        .controlSize(.small)
        .padding(20)
        .background(.quaternary.opacity(0.35))
    }
}

private struct Picture: View {
    let session: Session
    @Bindable var player: PsychoFrameController

    var body: some View {
        let config = player.configuration
        VStack(alignment: .leading, spacing: 12) {
            Picker("Decoder", selection: Binding(get: { config.decoderPolicy }, set: {
                session.configure(decoder: $0, burst: config.isEnabled(.frameStepAudioBurst))
            })) {
                Text("Automatic").tag(DecoderPolicy.automatic)
                Text("Raw software").tag(DecoderPolicy.forceSoftwareRaw)
            }
            Picker("Crop", selection: $player.viewportDisplayPolicy.cropMode) {
                Text("MKV pixel crop").tag(CropMode.mkvPixelCrop)
                Text("Raw coded").tag(CropMode.rawCoded)
            }
            Picker("Aspect", selection: $player.viewportDisplayPolicy.aspectMode) {
                Text("Display DAR").tag(AspectMode.displayDAR)
                Text("Storage pixels").tag(AspectMode.storagePAR)
            }
            Picker("Scaling", selection: $player.viewportDisplayPolicy.scalingFilter) {
                Text("Linear").tag(ScalingFilter.linear)
                Text("Nearest").tag(ScalingFilter.nearest)
            }
            Picker("Color", selection: $player.colorOverride) {
                Text("Source").tag(ColorOverride?.none)
                Text("BT.601 limited").tag(Optional(ColorOverride(matrix: .bt601, range: .limited)))
                Text("BT.709 limited").tag(Optional(ColorOverride(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited)))
                Text("BT.709 full").tag(Optional(ColorOverride(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .full)))
                Text("BT.2020 PQ").tag(Optional(ColorOverride(primaries: .bt2020, transfer: .pq, matrix: .bt2020)))
            }.disabled(!session.loaded)
            Toggle("Auto deinterlace", isOn: Binding(get: { player.deinterlaceMode == .automatic }, set: { on in
                session.perform { await player.setDeinterlaceMode(on ? .automatic : .off) }
            })).disabled(!session.loaded)
        }
        .pickerStyle(.menu)
        Divider()
        HStack {
            Text("Transform").font(.headline)
            Spacer()
            Button("Reset") { player.viewportTransform = .identity }
        }
        LabeledContent("Zoom") {
            Slider(value: $player.viewportTransform.zoom, in: 1...4, step: 0.25)
            Text("\(player.viewportTransform.zoom.formatted())×").monospacedDigit().frame(width: 44)
        }
        let size = player.videoContentRect.size
        Slider(value: $player.viewportTransform.pan.x, in: -max(1, size.width / 2)...max(1, size.width / 2)) {
            Text("Pan X")
        }
        Slider(value: $player.viewportTransform.pan.y, in: -max(1, size.height / 2)...max(1, size.height / 2)) {
            Text("Pan Y")
        }
    }
}

private struct TrackControls: View {
    @Bindable var session: Session

    var body: some View {
        let player = session.player
        let slot = player.activeLiveASSSlot
        let config = player.configuration
        Text("Audio").font(.headline)
        Picker("Track", selection: Binding(get: { player.tracks?.selectedAudio }, set: { id in
            session.perform { try await player.selectAudioTrack(id) }
        })) {
            Text(player.externalAudioSource == nil ? "Off" : "External").tag(Int?.none)
            ForEach(player.tracks?.audio ?? []) { track in
                Text("#\(track.id)  \(track.language ?? "")  \(track.codec)").tag(Optional(track.id))
            }
        }
        HStack {
            Button("Attach audio...") { session.choose(audio: true) }
            if let external = player.externalAudioSource {
                Button("Detach") { session.perform { try await player.attachExternalAudio(nil) } }
                    .help(external.url.lastPathComponent)
            }
        }
        Toggle("60 ms step audio", isOn: Binding(get: { config.isEnabled(.frameStepAudioBurst) }, set: {
            session.configure(decoder: config.decoderPolicy, burst: $0)
        }))
        if !config.audioOutputEnabled { Text("Silent session").foregroundStyle(.secondary) }
        if let peak = session.burstPeak {
            LabeledContent("Last burst peak", value: peak, format: .percent.precision(.fractionLength(1)))
        }
        Divider()
        Text("Subtitles").font(.headline)
        Picker("Embedded", selection: Binding(get: { player.selectedSubtitleTrackID }, set: { id in
            session.perform { try await player.selectSubtitleTrack(id) }
        })) {
            Text("Off").tag(Int?.none)
            ForEach(player.tracks?.subtitles ?? []) { track in
                if case .embedded(let id) = track.id {
                    Text("#\(id)  \(track.language ?? "")  \(track.codec ?? "")").tag(Optional(id))
                }
            }
        }
        Toggle("Show embedded", isOn: Binding(get: { player.embeddedSubtitlesVisible }, set: { visible in
            session.perform { await player.setSubtitleVisibility(embedded: visible, liveOverride: player.liveASSOverrideVisible) }
        }))
        Toggle("Show live ASS", isOn: Binding(get: { player.liveASSOverrideVisible }, set: { visible in
            session.perform { await player.setSubtitleVisibility(embedded: player.embeddedSubtitlesVisible, liveOverride: visible) }
        }))
        Picker("Active slot", selection: Binding(get: { slot }, set: { selection in
            session.perform { await player.setActiveLiveASSSlot(selection) }
        })) {
            Text("Primary").tag(LiveASSSlot.primary)
            Text("Secondary").tag(LiveASSSlot.secondary)
        }.pickerStyle(.segmented)
        TextEditor(text: Binding(get: { session.scripts[slot] ?? "" }, set: { session.scripts[slot] = $0 }))
            .font(.body.monospaced()).frame(height: 160).accessibilityLabel("ASS script")
        HStack {
            Button("Apply live") {
                let text = session.scripts[slot]
                session.perform {
                    try await player.setLiveASSOverride(text, slot: slot)
                    session.installed[slot] = text
                }
            }
            Button("Remove") {
                session.perform {
                    try await player.setLiveASSOverride(nil, slot: slot)
                    session.installed[slot] = nil
                }
            }.disabled(session.installed[slot] == nil)
        }
    }
}

private struct Tools: View {
    let session: Session
    @State private var milliseconds = 0
    @State private var subtitles = true

    var body: some View {
        if case .dvdTitle(let url, let title, _) = session.source {
            Picker("DVD title", selection: Binding(get: { title }, set: { session.open(url, title: $0) })) {
                ForEach(session.titles) { item in
                    Text("#\(item.id)  \(item.chapters.count) chapters").tag(item.id).disabled(item.isStub)
                }
            }
            Divider()
        }
        Text("Off-clock capture").font(.headline)
        TextField("Position (ms)", value: $milliseconds, format: .number.grouping(.never))
        Toggle("Include subtitles", isOn: $subtitles)
        Button("Capture frame", systemImage: "camera") {
            session.perform {
                session.capture = try await session.player.captureFrame(atMs: Double(milliseconds), includeSubtitles: subtitles)
            }
        }.disabled(milliseconds < 0)
    }
}

private struct PipelineHUD: View {
    let player: PsychoFrameController
    let mock: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25, paused: mock || player.mediaInfo == nil)) { _ in
            let pipeline = player.activePipelineInfo
            let metrics = player.diagnostics
            let raw = player.configuration.decoderPolicy == .forceSoftwareRaw
            VStack(alignment: .leading, spacing: 8) {
                Label("Pipeline", systemImage: "waveform.path.ecg").font(.headline)
                if mock {
                    Text(raw ? "MPEG-2  ·  Software  ·  720 × 480" : "H.264  ·  VideoToolbox  ·  1920 × 1080")
                    Text(raw ? "BT.601  /  Limited  /  8-bit" : "BT.709  /  Limited  /  8-bit")
                    Text("25 fps    1.4 ms    0 drops    +0 ms")
                } else if let pipeline, let metrics {
                    Text("\(pipeline.decoderName)  ·  \(pipeline.isHardwareAccelerated ? "Hardware" : "Software")  ·  \(pipeline.codedSize.width) × \(pipeline.codedSize.height)")
                    Text(pipeline.colorSpaceSummary).foregroundStyle(.secondary)
                    Text(String(format: "%.1f fps   %.2f ms   %d drops   %+.1f ms",
                                metrics.effectiveFPS, metrics.lastDecodeTimeMs, metrics.droppedFrameCount, metrics.avSyncOffsetMs))
                } else {
                    Text("No video loaded").foregroundStyle(.secondary)
                }
            }.font(.callout).monospacedDigit()
        }
    }
}
