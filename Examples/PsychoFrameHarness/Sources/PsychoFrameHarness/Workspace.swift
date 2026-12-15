import AppKit
import PsychoFrame
import SwiftUI

/// Video-first window: a black stage with the viewport, floating glass transport and an
/// optional floating inspector panel that narrows the stage instead of covering the picture.
struct Workspace: View {
    @Bindable var session: Session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            Stage(session: session)
            if session.showInspector {
                Inspector(session: session)
                    .frame(width: 340)
                    .padding([.top, .bottom, .trailing], 8)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    .zIndex(1)
            }
        }
        .background { Color.black.ignoresSafeArea() }
        .toolbar { HarnessToolbar(session: session) }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .disabled(session.testing)
        .alert("PsychoFrame error", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
            Button("OK") { session.error = nil }
        } message: { Text(session.error ?? "") }
        .sheet(isPresented: Binding(get: { session.capture != nil }, set: { if !$0 { session.capture = nil } })) {
            if let image = session.capture { CaptureSheet(image: image) { session.capture = nil } }
        }
    }
}

private struct HarnessToolbar: ToolbarContent {
    @Bindable var session: Session

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Button("Open Media…", systemImage: "film") { session.choose(.media) }
                Button("Open DVD Folder or ISO…", systemImage: "opticaldisc") { session.choose(.disc) }
                Divider()
                Button("Load Subtitle File…", systemImage: "captions.bubble") { session.choose(.subtitle) }
                    .disabled(!session.loaded || session.mock)
            } label: {
                Label("Open", systemImage: "folder")
            } primaryAction: {
                session.choose(.media)
            }
            .help("Open media (Command-O). Hold for DVD and subtitle files.")
        }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup(placement: .primaryAction) {
            Toggle(isOn: Binding(get: { session.overlaysVisible }, set: { _ in session.toggleOverlays() })) {
                Label("Safe Area and Subtitle Bounds", systemImage: "viewfinder")
            }
            .help("Safe area and subtitle bounds overlay (G)")
            Toggle(isOn: Binding(get: { session.showInspector }, set: { show in
                withAnimation(.smooth(duration: 0.45)) { session.showInspector = show }
            })) {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .help("Show or hide the inspector (Command-I)")
        }
    }
}

/// The black canvas. Only this view reads play state, so the viewport never re-renders on ticks.
private struct Stage: View {
    let session: Session
    @State private var targeted = false
    @State private var idle = false
    @State private var idleTimer = IdleTimer()

    var body: some View {
        let playing = session.player.playbackState == .playing
        let chromeHidden = playing && idle && !session.mock
        ZStack(alignment: .bottom) {
            Picture(session: session)
            if session.loaded {
                TransportBar(session: session)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 20)
                    .frame(maxWidth: 860)
                    .opacity(chromeHidden ? 0 : 1)
                    .allowsHitTesting(!chromeHidden)
                    .disabled(session.loading || !session.loaded)
            }
        }
        .overlay(alignment: .top) { FlashBanner(session: session).padding(.top, 16) }
        .overlay {
            if session.loading {
                ProgressView("Loading media…")
                    .padding(20)
                    .harnessGlass(in: .rect(cornerRadius: 16))
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self, isEnabled: session.acceptsMedia) { urls, _ in
            if !urls.isEmpty { session.open(urls) }
        }
        .onDropSessionUpdated { drop in
            let active = drop.phase == .entering || drop.phase == .active
            if active != targeted { targeted = active }
        }
        .onContinuousHover { _ in
            // Only the idle flip invalidates the stage; pointer motion itself is not state.
            if idle { idle = false }
            idleTimer.restart { idle = true }
        }
        .animation(.easeOut(duration: 0.25), value: chromeHidden)
    }
}

@MainActor
private final class IdleTimer {
    private var task: Task<Void, Never>?

    func restart(after delay: Duration = .seconds(2.5), _ fire: @escaping @MainActor () -> Void) {
        task?.cancel()
        task = Task {
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { fire() }
        }
    }
}

private struct Picture: View {
    let session: Session
    @State private var content = CGRect.zero
    @Environment(\.displayScale) private var scale

    var body: some View {
        ZStack {
            if session.mock && session.loaded {
                SampleFrame(session: session)
            } else if !session.mock {
                PsychoFrameViewport(controller: session.player) { content = $0 }
            }
            if !session.loaded {
                EmptyStage(session: session)
            } else if !session.hasVideo {
                ContentUnavailableView(session.filename, systemImage: "waveform", description: Text("Audio only"))
            } else if !session.mock {
                SubtitleGuidesOverlay(player: session.player, rect: content, showBoxes: session.boxes,
                                      showSafe: session.guides, scale: scale)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}

private struct EmptyStage: View {
    let session: Session

    var body: some View {
        ContentUnavailableView {
            Label("Drop Media to Inspect", systemImage: "film.stack")
        } description: {
            Text("Video files, a VIDEO_TS folder, a UDF disc image or paired IFO, BUP and VOB files. "
                 + "Drop .ass, .srt or .vtt on a playing video to load the active live slot.")
        } actions: {
            VStack(spacing: 16) {
                HStack(spacing: 12) {
                    Button("Open Media…") { session.choose(.media) }
                        .buttonStyle(.borderedProminent)
                    Button("Open DVD…") { session.choose(.disc) }
                        .buttonStyle(.bordered)
                }
                Text(HarnessDelegate.purpose)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .overlay { Capsule().strokeBorder(.tertiary) }
            }
        }
        .frame(maxWidth: 520)
    }
}

private struct SubtitleGuidesOverlay: View {
    let player: PsychoFrameController
    let rect: CGRect
    let showBoxes: Bool
    let showSafe: Bool
    let scale: CGFloat

    var body: some View {
        Guides(rect: rect, boxes: showBoxes ? player.renderedSubtitleRects.map(\.normalizedRect) : [],
               safe: showSafe, scale: scale)
    }
}

/// 93% action-safe (white) and 90% title-safe (cyan) bounds; intersecting subtitle boxes turn red.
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
                let area = box.applying(.init(scaleX: rect.width, y: rect.height)).offsetBy(dx: rect.minX, dy: rect.minY)
                stroke(area, collision ? .red : .yellow)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Transient feedback for every shortcut, drawn as a leaf so the stage does not re-render.
private struct FlashBanner: View {
    let session: Session

    var body: some View {
        ZStack {
            if let flash = session.flash {
                Label(flash.text, systemImage: flash.symbol)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .harnessGlass(in: .capsule)
                    .id(flash.id)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.easeOut(duration: 0.18), value: session.flash)
        .allowsHitTesting(false)
    }
}

private struct CaptureSheet: View {
    let image: CGImage
    let done: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
            HStack {
                Text("Off-clock capture  ·  \(image.width) × \(image.height)").foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: done).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 820, height: 540)
    }
}

extension EnvironmentValues {
    /// Offscreen `cacheDisplay` cannot draw Liquid Glass or its vibrant text, so snapshots use a flat fill.
    @Entry var snapshotRendering = false
}

/// Liquid Glass in the app, an opaque stand-in for offscreen snapshots. Content inside stays dark,
/// because every glass surface in the harness floats over the black stage or the picture.
struct HarnessGlass<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.snapshotRendering) private var snapshot

    func body(content: Content) -> some View {
        if snapshot {
            content
                .environment(\.colorScheme, .dark)
                .background(Color(white: 0.13).opacity(0.94), in: shape)
                .overlay { shape.stroke(.white.opacity(0.12), lineWidth: 1) }
        } else {
            content
                .environment(\.colorScheme, .dark)
                .glassEffect(.regular, in: shape)
        }
    }
}

extension View {
    func harnessGlass(in shape: some Shape) -> some View {
        modifier(HarnessGlass(shape: shape))
    }
}
