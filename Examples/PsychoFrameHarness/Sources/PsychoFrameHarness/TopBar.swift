import AppKit
import PsychoFrame
import SwiftUI

/// The one docked bar above the stage: open actions and subtitle quick toggles leading, the media
/// title centered, view toggles trailing. It replaces floating toolbar items.
struct TopBar: View {
    let session: Session
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.snapshotRendering) private var snapshot
    @Environment(\.displayScale) private var scale
    /// Full screen hides the window buttons, so their inset collapses.
    @State private var fullScreen = false

    /// Matches the hidden title bar strip, so the window buttons center on the bar (measured on macOS 27).
    static let height: CGFloat = 32
    /// The close, minimize and zoom buttons end 69 pt from the leading edge.
    static let windowButtonsWidth: CGFloat = 80

    var body: some View {
        TopBarLayout(leadingInset: fullScreen ? 10 : Self.windowButtonsWidth, trailingInset: 10, spacing: 16) {
            LeadingGroup(session: session)
            CenterTitle(session: session)
            TrailingGroup(session: session, player: session.player)
        }
        // Custom chrome dims with the window, like the system title bar.
        .opacity(appearsActive || snapshot ? 1 : 0.55)
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .background { DragArea() }
        .overlay(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.09)).frame(height: 1 / scale)
        }
        .overlay(alignment: .leading) {
            if snapshot { WindowButtonMarks() }
        }
        .hoverHelpRegion(.topBar)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            fullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            fullScreen = false
        }
    }
}

/// Empty bar space moves the window and follows the system double-click setting.
private struct DragArea: View {
    var body: some View {
        Rectangle()
            .fill(Color(white: 0.085))
            .gesture(WindowDragGesture())
            .simultaneousGesture(TapGesture(count: 2).onEnded { DragArea.titleBarDoubleClick() })
            .allowsWindowActivationEvents(true)
    }

    @MainActor
    static func titleBarDoubleClick() {
        guard let window = NSApp.keyWindow else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.miniaturize(nil)
        case "None": break
        default: window.zoom(nil)
        }
    }
}

/// Snapshots render without a window, so these marks show where the window buttons sit.
private struct WindowButtonMarks: View {
    var body: some View {
        HStack(spacing: 9) {
            ForEach(0..<3, id: \.self) { _ in
                Circle().fill(.white.opacity(0.2)).frame(width: 14, height: 14)
            }
        }
        .padding(.leading, 9)
        .allowsHitTesting(false)
    }
}

private struct LeadingGroup: View {
    let session: Session

    var body: some View {
        HStack(spacing: 2) {
            Button { session.choose(.media) } label: { Label("Open Media", systemImage: "film") }
                .buttonStyle(BarButtonStyle())
                .hoverHelp(.openMedia)
            Button { session.choose(.disc) } label: { Label("Open Disc", systemImage: "opticaldisc") }
                .buttonStyle(BarButtonStyle())
                .hoverHelp(.openDisc)
            if session.loaded {
                BarDivider()
                SubtitleToggles(session: session, player: session.player)
            }
        }
        .disabled(!session.acceptsMedia)
    }
}

private struct SubtitleToggles: View {
    let session: Session
    let player: PsychoFrameController

    var body: some View {
        let visible = player.embeddedSubtitlesVisible || player.liveASSOverrideVisible
        BarToggle(title: "Subtitles", symbol: visible ? "captions.bubble.fill" : "captions.bubble", isOn: visible) {
            session.toggleSubtitles()
        }
        .hoverHelp(.subtitlesQuick)
        Button { session.choose(.subtitle) } label: { Label("Load Subtitle File", systemImage: "plus.bubble") }
            .buttonStyle(BarButtonStyle(iconOnly: true))
            .hoverHelp(.loadSubtitle)
    }
}

private struct CenterTitle: View {
    let session: Session

    var body: some View {
        let title = session.loaded ? session.filename : "Psycho Frame"
        // Drops the badge before the title starts to truncate.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                titleText(title)
                PurposeBadge()
            }
            titleText(title)
        }
    }

    private func titleText(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .lineLimit(1)
            .truncationMode(.middle)
            .hoverHelp(session.loaded ? .mediaTitle : .purpose)
    }
}

private struct PurposeBadge: View {
    var body: some View {
        Text(HarnessDelegate.purpose)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 1)
            .background(.white.opacity(0.05), in: .capsule)
            .overlay { Capsule().strokeBorder(.white.opacity(0.14)) }
            .hoverHelp(.purpose)
    }
}

private struct TrailingGroup: View {
    let session: Session
    let player: PsychoFrameController

    var body: some View {
        HStack(spacing: 2) {
            if player.viewportTransform != .identity {
                let percent = Int((player.viewportTransform.zoom * 100).rounded())
                Button { session.resetZoom() } label: {
                    Label("\(percent)%", systemImage: "arrow.counterclockwise")
                        .monospacedDigit()
                }
                .buttonStyle(BarButtonStyle())
                .accessibilityLabel("Reset zoom from \(percent)%")
                .hoverHelp(.zoomReset)
            }
            BarToggle(title: "Safe Area and Subtitle Bounds", symbol: "viewfinder", isOn: session.overlaysVisible) {
                session.toggleOverlays()
            }
            .hoverHelp(.overlays)
            BarDivider()
            BarToggle(title: "Inspector", symbol: "sidebar.trailing", isOn: session.showInspector) {
                withAnimation(.smooth(duration: 0.45)) { session.showInspector.toggle() }
            }
            .hoverHelp(.inspector)
        }
    }
}

private struct BarToggle: View {
    let title: String
    let symbol: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { Label(title, systemImage: symbol) }
            .buttonStyle(BarButtonStyle(isOn: isOn, iconOnly: true))
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(isOn ? "On" : "Off")
    }
}

private struct BarDivider: View {
    var body: some View {
        Rectangle()
            .fill(.white.opacity(0.12))
            .frame(width: 1, height: 14)
            .padding(.horizontal, 6)
    }
}

/// Flat bar button: no capsule at rest, a soft fill on hover and press, accent when a toggle is on.
private struct BarButtonStyle: ButtonStyle {
    var isOn = false
    var iconOnly = false

    func makeBody(configuration: Configuration) -> some View {
        BarButton(configuration: configuration, isOn: isOn, iconOnly: iconOnly)
    }
}

private struct BarButton: View {
    let configuration: ButtonStyleConfiguration
    let isOn: Bool
    let iconOnly: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Group {
            if iconOnly {
                configuration.label.labelStyle(.iconOnly).frame(width: 28)
            } else {
                configuration.label.labelStyle(.titleAndIcon).padding(.horizontal, 9)
            }
        }
        .font(.callout.weight(.medium))
        .foregroundStyle(isOn ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary.opacity(0.88)))
        .frame(height: 24)
        .background(fill, in: shape)
        .contentShape(shape)
        .opacity(isEnabled ? 1 : 0.4)
        .onHover { hovering = $0 }
    }

    private var fill: Color {
        if configuration.isPressed { return .white.opacity(0.16) }
        if isOn { return Color.accentColor.opacity(0.2) }
        return hovering && isEnabled ? .white.opacity(0.08) : .clear
    }
}

/// Leading and trailing groups hug the edges. The center group stays centered on the window
/// while it fits, then slides toward the roomier side, then truncates.
private struct TopBarLayout: Layout {
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let ideal = leadingInset + trailingInset + sizes.reduce(0) { $0 + $1.width } + spacing * 2
        return CGSize(width: proposal.width ?? ideal, height: proposal.height ?? (sizes.map(\.height).max() ?? 0))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let leading = subviews[0].sizeThatFits(.unspecified)
        let trailing = subviews[2].sizeThatFits(.unspecified)
        subviews[0].place(at: CGPoint(x: bounds.minX + leadingInset, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(leading))
        subviews[2].place(at: CGPoint(x: bounds.maxX - trailingInset, y: bounds.midY), anchor: .trailing,
                          proposal: ProposedViewSize(trailing))
        let minX = bounds.minX + leadingInset + leading.width + spacing
        let maxX = bounds.maxX - trailingInset - trailing.width - spacing
        let room = max(0, maxX - minX)
        let width = min(subviews[1].sizeThatFits(ProposedViewSize(width: room, height: bounds.height)).width, room)
        let x = min(max(bounds.midX - width / 2, minX), maxX - width)
        subviews[1].place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: width, height: bounds.height))
    }
}
