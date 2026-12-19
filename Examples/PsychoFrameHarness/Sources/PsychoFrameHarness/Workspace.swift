import AppKit
import PsychoFrame
import SwiftUI

/// Video-first window: one docked top bar over a black stage with the viewport and floating glass
/// transport, plus an optional floating inspector panel that narrows the stage instead of covering
/// the picture. Hover tips draw in one window-level overlay, so no scroll view or panel clips them.
struct Workspace: View {
    @Bindable var session: Session
    @State private var hoverHelp = HoverHelpCenter()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            TopBar(session: session)
            HStack(spacing: 0) {
                Stage(session: session)
                if session.showInspector {
                    Inspector(session: session)
                        .frame(width: 340)
                        .hoverHelpRegion(.inspector)
                        .padding([.top, .bottom, .trailing], 8)
                        .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                        .zIndex(1)
                }
            }
        }
        .background { Color.black.ignoresSafeArea() }
        // The bar takes the hidden title bar strip; the window buttons sit on its leading inset.
        .ignoresSafeArea(.container, edges: .top)
        .coordinateSpace(.named(HoverHelpCenter.space))
        .overlay { HoverHelpOverlay(center: hoverHelp) }
        .environment(hoverHelp)
        .disabled(session.testing)
        .alert("PsychoFrame error", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
            Button("OK") { session.error = nil }
        } message: { Text(session.error ?? "") }
        .sheet(isPresented: $session.showJump) { JumpSheet(session: session) }
        .sheet(isPresented: Binding(get: { session.capture != nil }, set: { if !$0 { session.capture = nil } })) {
            if let image = session.capture { CaptureSheet(image: image) { session.capture = nil } }
        }
    }
}

/// The black canvas. Only this view reads play state, so the viewport never re-renders on ticks.
private struct Stage: View {
    let session: Session
    @Environment(HoverHelpCenter.self) private var hoverHelp: HoverHelpCenter?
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
        .onChange(of: chromeHidden) { _, hidden in
            // A transport tip must not outlive the transport it explains.
            if hidden { hoverHelp?.dismiss() }
        }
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
    /// Drag translation already applied to the pan.
    @GestureState private var dragged: CGSize?
    @GestureState private var pinching = false
    @Environment(HoverHelpCenter.self) private var hoverHelp: HoverHelpCenter?
    @Environment(\.displayScale) private var scale

    var body: some View {
        ZStack {
            if session.mock && session.loaded {
                SampleFrame(session: session)
            } else if !session.mock {
                if let follower = session.comparison.follower {
                    ComparisonStage(session: session, follower: follower)
                } else {
                    PsychoFrameViewport(controller: session.player) { content = $0 }
                }
            }
            if !session.loaded {
                EmptyStage(session: session)
            } else if !session.hasVideo {
                ContentUnavailableView(session.filename, systemImage: "waveform", description: Text("Audio only"))
            } else if !session.mock && session.comparison.follower == nil {
                if probing { ProbeOverlay(cursor: session.cursor, rect: content) }
                SubtitleGuidesOverlay(player: session.player, rect: content, showBoxes: session.boxes,
                                      showSafe: session.guides, scale: scale)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .contentShape(Rectangle())
        .onGeometryChange(for: CGSize.self) { $0.size } action: { session.stageSize = $0 }
        // Only the picture: the transport, top bar and inspector sit outside this view, and the
        // empty stage buttons are not shown while the gestures are enabled.
        .onChange(of: session.player.viewportDisplayPolicy) { session.clampPan() }
        .gesture(stageGesture, isEnabled: interactive && !probing && session.comparison.follower == nil)
        // Beside the clicks and the drag, so a pinch never waits for them to fail or delays them.
        .simultaneousGesture(pinchGesture, isEnabled: interactive)
    }

    private var probing: Bool { session.showInspector && session.workbench == .scopes && session.options.scopes }

    private var interactive: Bool { !session.mock && session.loaded && session.hasVideo }

    /// Double-click toggles full screen like Control-Command-F. A single click ends text editing so
    /// player shortcuts work again. A drag takes precedence once it crosses the pan threshold.
    private var stageGesture: some Gesture {
        let clicks = TapGesture(count: 2)
            .onEnded { HarnessDelegate.toggleFullScreen() }
            .exclusively(before: TapGesture().onEnded { NSApp.keyWindow?.makeFirstResponder(nil) })
        return DragGesture(minimumDistance: 4)
            .updating($dragged) { value, applied, _ in
                // Only the movement since the last tick, so a pinch or a shortcut mid-drag never
                // sends the picture back to where the drag began.
                let last = applied ?? .zero
                applied = value.translation
                guard !pinching else { return }
                session.pan(by: CGSize(width: value.translation.width - last.width,
                                       height: value.translation.height - last.height))
            }
            .exclusively(before: clicks)
    }

    /// Trackpad pinch: the baseline is taken once per gesture and every tick scales from it. The
    /// release applies its own magnification with the same math and shows the only banner.
    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .updating($pinching) { _, active, _ in
                guard !active else { return }
                active = true
                hoverHelp?.dismiss()
                session.beginPinch()
            }
            .onChanged { session.pinch($0.magnification) }
            .onEnded { session.endPinch($0.magnification) }
    }
}

private struct EmptyStage: View {
    let session: Session

    var body: some View {
        ContentUnavailableView {
            Label("Drop Media to Inspect", systemImage: "film.stack")
        } description: {
            Text("Video files, a VIDEO_TS folder, a DVD image, paired IFO, BUP and VOB files, or a decrypted Blu-ray folder or .mpls playlist. "
                 + "Drop .ass, .srt or .vtt on a playing video to load the active live slot.")
        } actions: {
            HStack(spacing: 12) {
                Button("Open Media…") { session.choose(.media) }
                    .buttonStyle(.borderedProminent)
                    .hoverHelp(.openMedia)
                Button("Open Disc…") { session.choose(.disc) }
                    .buttonStyle(.bordered)
                    .hoverHelp(.openDisc)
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
