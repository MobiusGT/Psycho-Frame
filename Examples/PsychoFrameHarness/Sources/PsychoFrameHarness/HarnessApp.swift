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
                .onDisappear { Task { await session.player.teardown() } }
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
                    .dropDestination(for: URL.self, isEnabled: !session.busy) { urls, _ in
                        if let url = urls.first { session.open(url) }
                    }
                Transport(session: session)
                    .disabled(!session.loaded)
                    .padding(16)
            }
            Divider()
            Inspector(session: session).frame(width: 316)
        }
        .disabled(session.busy || session.testing)
        .overlay { if session.busy { ProgressView().controlSize(.small) } }
        .background(Color(nsColor: .windowBackgroundColor))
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
                        description: Text("Choose a video file or a VIDEO_TS folder."))
                } else {
                    Guides(rect: content, boxes: session.boxes ? session.player.renderedSubtitleRects.map(\.normalizedRect) : [],
                           safe: session.guides, scale: scale)
                }
            }
        }
        .clipped()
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
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                Button("Back one frame", systemImage: "backward.frame.fill") {
                    session.perform { _ = try await player.stepFrame(by: -1) }
                }
                Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
                    session.perform { if playing { await player.pause() } else { await player.play() } }
                }.font(.title2).keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Forward one frame", systemImage: "forward.frame.fill") {
                    session.perform { _ = try await player.stepFrame(by: 1) }
                }
                Spacer()
                if session.mock {
                    Text("00:00:01.480   F 37").monospaced().font(.headline)
                } else if session.loaded {
                    ClockReadout(clock: player.clock, index: player.packetIndex)
                }
                Spacer()
                Picker("Speed", selection: Binding(get: { player.rate }, set: { rate in
                    session.perform { await player.setRate(rate) }
                })) {
                    ForEach([0.25, 0.5, 1.0, 2.0], id: \.self) { Text("\($0.formatted())×") }
                }.pickerStyle(.segmented).fixedSize()
            }
            .labelStyle(.iconOnly).labelsHidden().buttonStyle(.borderless)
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

    private func field(_ label: String, _ value: Binding<Int>) -> some View {
        HStack(spacing: 4) {
            Text(label)
            TextField(label, value: value, format: .number.grouping(.never)).frame(width: 66)
                .monospacedDigit().multilineTextAlignment(.trailing)
        }
    }
}

private struct ClockReadout: View {
    let clock: PlaybackClock
    let index: VideoPacketIndex?
    @State private var ms = 0

    var body: some View {
        let frame = index?.snapToNearestFrame(ms: Double(ms))?.frameIndex
        Text(String(format: "%02d:%02d:%02d.%03d   F ", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
             + (frame.map(String.init) ?? "-"))
            .font(.headline.monospaced())
            .task(id: ObjectIdentifier(clock)) {
                for await time in clock.times(every: .milliseconds(33)) {
                    ms = max(0, Int(time.seconds * 1000))
                }
            }
    }
}
