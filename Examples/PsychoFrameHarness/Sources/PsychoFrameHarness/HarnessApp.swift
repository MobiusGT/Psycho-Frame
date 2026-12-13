import AppKit
import PsychoFrame
import SwiftUI

struct HarnessApp: App {
    @State private var session = Session()

    var body: some Scene {
        Window("Psycho Frame", id: "main") {
            Workspace(session: session)
                .frame(minWidth: 940, minHeight: 610)
                .navigationTitle(session.filename)
                .preferredColorScheme(.dark)
                .onDisappear { session.close() }
        }
        .defaultSize(width: 1180, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Media...") { session.choose() }.keyboardShortcut("o")
            }
        }
    }
}

struct Workspace: View {
    @Bindable var session: Session
    @State private var keyMonitor: Any?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 16) {
                    Button("Open...", systemImage: "folder") { session.choose() }
                    Text(session.filename).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Toggle("Safe areas", isOn: $session.guides)
                    Toggle("Subtitle boxes", isOn: $session.boxes)
                }
                .padding(16)
                Viewer(session: session)
                    .dropDestination(for: URL.self, isEnabled: session.acceptsMedia) { urls, _ in
                        if !urls.isEmpty { session.open(urls) }
                    }
                Transport(session: session)
                    .disabled(!session.loaded || session.loading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }
            Divider()
            Inspector(session: session).frame(width: 316).disabled(session.loading)
        }
        .disabled(session.busy || session.testing)
        .overlay {
            if session.loading {
                ProgressView("Loading media...").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .allowsHitTesting(false)
            } else if session.busy {
                ProgressView().controlSize(.small)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { installKeyMonitor() }
        .onDisappear { removeKeyMonitor() }
        .alert("Media error", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
            Button("OK") { session.error = nil }
        } message: { Text(session.error ?? "") }
        .sheet(isPresented: Binding(get: { session.capture != nil }, set: { if !$0 { session.capture = nil } })) {
            if let image = session.capture {
                VStack {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                    HStack {
                        Text("QC capture  ·  \(image.width) × \(image.height)")
                        Spacer()
                        Button("Done") { session.capture = nil }.keyboardShortcut(.cancelAction)
                    }
                }.padding().frame(width: 800, height: 530)
            }
        }
    }

    private func installKeyMonitor() {
        guard !session.mock, keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [session] event in
            handleKeyEvent(event, session: session)
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func handleKeyEvent(_ event: NSEvent, session: Session) -> NSEvent? {
        guard session.loaded, !session.loading, !session.busy, !session.testing,
              session.capture == nil, session.error == nil,
              NSApp.keyWindow?.attachedSheet == nil else { return event }
        if let responder = NSApp.keyWindow?.firstResponder,
           responder is NSTextView || responder is NSText {
            return event
        }
        let modifiers = event.modifierFlags.intersection([.shift, .option, .command, .control])
        switch event.keyCode {
        case 49 where modifiers.isEmpty:
            session.togglePlayPause()
            return nil
        case 123, 124:
            let forward = event.keyCode == 124
            if modifiers.isEmpty {
                session.stepFrames(forward ? 1 : -1)
                return nil
            }
            if modifiers == .shift {
                session.jumpSeconds(forward ? 5 : -5)
                return nil
            }
            if modifiers == .option {
                session.jumpSeconds(forward ? 30 : -30)
                return nil
            }
            if modifiers == .command {
                session.jumpKeyframe(forward ? .forward : .backward)
                return nil
            }
            return event
        default:
            return event
        }
    }
}

private struct Viewer: View {
    let session: Session
    @State private var content = CGRect.zero
    @Environment(\.displayScale) private var scale

    var body: some View {
        ZStack {
            Color.black
            if session.mock {
                SampleFrame(session: session)
            } else {
                PsychoFrameViewport(controller: session.player) { content = $0 }
                if !session.loaded {
                    ContentUnavailableView("Drop media here", systemImage: "film.stack",
                        description: Text("Choose media, paired IFO/BUP/VOB files, a VIDEO_TS folder or a DVD ISO."))
                } else if session.player.mediaInfo?.videoStreamIndex == nil {
                    ContentUnavailableView(session.filename, systemImage: "waveform")
                } else {
                    SubtitleGuidesOverlay(
                        player: session.player,
                        rect: content,
                        showBoxes: session.boxes,
                        showSafe: session.guides,
                        scale: scale
                    )
                }
            }
        }
        .clipped()
    }
}

private struct SubtitleGuidesOverlay: View {
    let player: PsychoFrameController
    let rect: CGRect
    let showBoxes: Bool
    let showSafe: Bool
    let scale: CGFloat

    var body: some View {
        Guides(
            rect: rect,
            boxes: showBoxes ? player.renderedSubtitleRects.map(\.normalizedRect) : [],
            safe: showSafe,
            scale: scale
        )
    }
}

struct Guides: View {
    let rect: CGRect
    let boxes: [CGRect]
    let safe: Bool
    let scale: CGFloat

    var body: some View {
        Canvas { context, _ in
            guard !rect.isEmpty else { return }
            func stroke(_ area: CGRect, _ color: Color) {
                let pixel = area.applying(.init(scaleX: scale, y: scale)).integral
                let aligned = pixel.insetBy(dx: 0.5, dy: 0.5).applying(.init(scaleX: 1 / scale, y: 1 / scale))
                context.stroke(Path(aligned), with: .color(color), lineWidth: 1 / scale)
            }
            if safe {
                stroke(rect.insetBy(dx: rect.width * 0.035, dy: rect.height * 0.035), .white.opacity(0.7))
                stroke(rect.insetBy(dx: rect.width * 0.05, dy: rect.height * 0.05), .cyan)
            }
            for (index, box) in boxes.enumerated() {
                let collision = boxes.enumerated().contains { $0.offset != index && $0.element.intersects(box) }
                let area = box.applying(.init(scaleX: rect.width, y: rect.height))
                    .offsetBy(dx: rect.minX, dy: rect.minY)
                stroke(area, collision ? .red : .yellow)
            }
        }.allowsHitTesting(false)
    }
}

private struct Transport: View {
    let session: Session
    @State private var a = 500
    @State private var b = 2500
    @State private var lead = 250
    @State private var loop = true

    var body: some View {
        let player = session.player
        let playing = player.playbackState == .playing
        VStack(spacing: 10) {
            TimelineScrubber(
                clock: player.clock,
                duration: session.mock ? 3.0 : (player.durationSeconds ?? 0),
                index: player.packetIndex,
                mock: session.mock,
                onScrub: { session.scrub(toSeconds: $0) },
                onCommit: { session.commitSeek(toSeconds: $0) }
            )
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    iconButton("Previous keyframe", systemImage: "backward.end.fill", help: "Previous Keyframe (Cmd+Left)") {
                        session.jumpKeyframe(.backward)
                    }
                    jumpChip("-30s", help: "Back 30 seconds (Option+Left)") { session.jumpSeconds(-30) }
                    jumpChip("-5s", help: "Back 5 seconds (Shift+Left)") { session.jumpSeconds(-5) }
                    jumpChip("-10f", help: "Back 10 frames") { session.stepFrames(-10) }
                    iconButton("Back one frame", systemImage: "backward.frame.fill", help: "Back 1 frame (Left)") {
                        session.stepFrames(-1)
                    }
                    Button {
                        session.togglePlayPause()
                    } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.title3)
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(playing ? "Pause" : "Play")
                    .help("Play / Pause (Space)")
                    iconButton("Forward one frame", systemImage: "forward.frame.fill", help: "Forward 1 frame (Right)") {
                        session.stepFrames(1)
                    }
                    jumpChip("+10f", help: "Forward 10 frames") { session.stepFrames(10) }
                    jumpChip("+5s", help: "Forward 5 seconds (Shift+Right)") { session.jumpSeconds(5) }
                    jumpChip("+30s", help: "Forward 30 seconds (Option+Right)") { session.jumpSeconds(30) }
                    iconButton("Next keyframe", systemImage: "forward.end.fill", help: "Next Keyframe (Cmd+Right)") {
                        session.jumpKeyframe(.forward)
                    }
                }
                Spacer(minLength: 8)
                VolumeControls(player: player)
                Spacer(minLength: 8)
                Picker("Speed", selection: Binding(get: { player.rate }, set: { rate in
                    session.setPlaybackRate(rate)
                })) {
                    ForEach([0.25, 0.5, 1.0, 2.0], id: \.self) { Text("\($0.formatted())×") }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            Divider()
            HStack(spacing: 10) {
                field("A", $a)
                field("B", $b)
                field("Pre-roll", $lead)
                Text("ms").foregroundStyle(.secondary)
                Spacer()
                Toggle("Loop", isOn: $loop)
                Button("Play A-B", systemImage: "repeat") {
                    session.perform {
                        try await player.playRange(.init(startMs: Double(a), endMs: Double(b)),
                                                   preRoll: .milliseconds(lead), loop: loop)
                    }
                }.disabled(a < 0 || b <= a || lead < 0)
            }.controlSize(.small)
        }
    }

    private func iconButton(_ label: String, systemImage: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.body)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .help(help)
    }

    private func jumpChip(_ title: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.monospacedDigit().weight(.medium))
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func field(_ label: String, _ value: Binding<Int>) -> some View {
        HStack(spacing: 4) {
            Text(label)
            TextField(label, value: value, format: .number.grouping(.never)).frame(width: 66)
                .monospacedDigit().multilineTextAlignment(.trailing)
        }
    }
}

private struct VolumeControls: View {
    @Bindable var player: PsychoFrameController

    var body: some View {
        let iconName: String = if player.isMuted || player.volume <= 0.001 {
            "speaker.slash.fill"
        } else if player.volume < 0.34 {
            "speaker.wave.1.fill"
        } else if player.volume < 0.67 {
            "speaker.wave.2.fill"
        } else {
            "speaker.wave.3.fill"
        }
        HStack(spacing: 6) {
            Button {
                player.isMuted.toggle()
            } label: {
                Image(systemName: iconName)
                    .font(.body)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(player.isMuted ? "Unmute" : "Mute")
            .help(player.isMuted ? "Unmute audio" : "Mute audio")

            Slider(
                value: Binding(
                    get: { Double(player.volume) },
                    set: { newValue in
                        player.volume = Float(newValue)
                        if newValue > 0, player.isMuted {
                            player.isMuted = false
                        }
                    }
                ),
                in: 0...1
            )
            .controlSize(.small)
            .frame(width: 68)
            .accessibilityLabel("Volume")
            .help("Output volume")
        }
    }
}

private struct TimelineScrubber: View {
    let clock: PlaybackClock
    let duration: Double
    let index: VideoPacketIndex?
    let mock: Bool
    let onScrub: (Double) -> Void
    let onCommit: (Double) -> Void

    @State private var currentSeconds = 0.0
    @State private var isDragging = false
    @State private var dragSeconds = 0.0
    @State private var isHovering = false

    var body: some View {
        let total = max(0, duration)
        let displayed = mock ? 1.48 : (isDragging ? dragSeconds : currentSeconds)
        let progress = total > 0 ? min(1, max(0, displayed / total)) : 0
        let frameText: String = if mock {
            "37"
        } else if let idx = index?.snapToNearestFrame(ms: displayed * 1_000.0)?.frameIndex {
            String(idx)
        } else {
            "-"
        }

        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text("\(Self.formatTimecode(displayed))   F \(frameText)")
                    .font(.callout.monospaced().weight(.medium))
                Spacer()
                Text(total > 0 ? Self.formatTimecode(total) : "00:00:00.000")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let thumbDiameter: CGFloat = (isDragging || isHovering) ? 13 : 11
                let fillWidth = max(0, min(width, width * progress))
                let thumbX = min(max(thumbDiameter / 2, fillWidth), width - thumbDiameter / 2)

                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.16))
                        .frame(height: 5)
                    Capsule(style: .continuous)
                        .fill(Color.accentColor)
                        .frame(width: fillWidth, height: 5)
                    Circle()
                        .fill(Color.white)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .position(x: thumbX, y: geo.size.height / 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard !mock, total > 0 else { return }
                            let fraction = min(1, max(0, value.location.x / width))
                            let target = fraction * total
                            isDragging = true
                            dragSeconds = target
                            onScrub(target)
                        }
                        .onEnded { value in
                            guard !mock, total > 0 else {
                                isDragging = false
                                return
                            }
                            let fraction = min(1, max(0, value.location.x / width))
                            let target = fraction * total
                            currentSeconds = target
                            dragSeconds = target
                            isDragging = false
                            onCommit(target)
                        }
                )
            }
            .frame(height: 16)
            .accessibilityLabel("Timeline scrubber")
        }
        .task(id: ObjectIdentifier(clock)) {
            guard !mock else { return }
            for await time in clock.times(every: .milliseconds(33)) {
                if !isDragging, time.seconds.isFinite {
                    currentSeconds = max(0, time.seconds)
                }
            }
        }
    }

    private static func formatTimecode(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? max(0, seconds) : 0
        let ms = Int((clamped * 1_000.0).rounded())
        return String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1_000 % 60, ms % 1_000)
    }
}
