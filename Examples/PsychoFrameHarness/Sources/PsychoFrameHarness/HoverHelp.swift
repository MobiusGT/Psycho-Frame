import AppKit
import SwiftUI

/// One hover explanation: a title, an optional shortcut and one or two plain sentences.
struct HoverTip: Hashable {
    let title: String
    let shortcut: String?
    let detail: String

    init(_ title: String, shortcut: String? = nil, _ detail: String) {
        self.title = title
        self.shortcut = shortcut
        self.detail = detail
    }

    /// The same words for `.help`, which VoiceOver reads as the control's help.
    var helpText: String {
        if let shortcut { "\(title) (\(shortcut)). \(detail)" } else { "\(title). \(detail)" }
    }
}

extension View {
    /// Shows `tip` after a short dwell, anchored to this view and drawn by the window's
    /// `HoverHelpOverlay`, so scroll views and the inspector panel never clip it.
    func hoverHelp(_ tip: HoverTip, edge: VerticalEdge = .bottom, gap: CGFloat = 6) -> some View {
        modifier(HoverHelpModifier(tip: tip, edge: edge, gap: gap))
    }
}

extension EnvironmentValues {
    /// Snapshot mode shows the tip with this title without a pointer.
    @Entry var pinnedHoverTip: String?
    /// The chrome area a control sits in, which decides where its tip opens.
    @Entry var hoverHelpRegion = HoverHelpRegion.stage
}

/// Window areas with their own tip placement. A tip opens beside its area, never over a control.
enum HoverHelpRegion: Hashable {
    /// Below the top bar, left of the inspector.
    case topBar
    /// Above the transport (and the scrubber preview), left of the inspector.
    case transportBar
    /// Left of the inspector, between the top bar and the transport.
    case inspector
    /// Beside the control on its preferred edge.
    case stage
}

/// Live frames of the chrome areas in the hover space. `.null` when an area is not shown.
struct HoverChrome: Equatable {
    var topBar = CGRect.null
    var transportBar = CGRect.null
    var inspector = CGRect.null

    subscript(region: HoverHelpRegion) -> CGRect {
        get {
            switch region {
            case .topBar: topBar
            case .transportBar: transportBar
            case .inspector: inspector
            case .stage: .null
            }
        }
        set {
            switch region {
            case .topBar: topBar = newValue
            case .transportBar: transportBar = newValue
            case .inspector: inspector = newValue
            case .stage: break
            }
        }
    }
}

extension View {
    /// Marks a chrome area: controls inside it place their tips by its rule, and its frame is
    /// reported so tips from every area keep clear of it.
    func hoverHelpRegion(_ region: HoverHelpRegion) -> some View {
        modifier(HoverRegionModifier(region: region))
    }
}

private struct HoverRegionModifier: ViewModifier {
    let region: HoverHelpRegion
    @Environment(HoverHelpCenter.self) private var center: HoverHelpCenter?

    func body(content: Content) -> some View {
        content
            .environment(\.hoverHelpRegion, region)
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(HoverHelpCenter.space))
            } action: { rect in
                center?.setChrome(region, rect)
            }
            .onDisappear { center?.setChrome(region, .null) }
    }
}

/// The frame of one hovered view. A plain class, so geometry updates never invalidate a view.
@MainActor
final class HoverAnchor {
    var rect = CGRect.null
}

/// Owns the one visible tip. Hover timing lives here so a tip can hand off to its neighbor
/// without a second dwell, the way system help tags do.
@MainActor @Observable
final class HoverHelpCenter {
    struct Presentation: Equatable {
        let id: ObjectIdentifier
        let tip: HoverTip
        let anchor: CGRect
        let edge: VerticalEdge
        let gap: CGFloat
        let region: HoverHelpRegion
    }

    nonisolated static let space = "harness.hover-help"
    private static let dwell = Duration.milliseconds(300)
    private static let handoff = Duration.milliseconds(400)

    private(set) var presented: Presentation?
    /// Changes only on layout (resize, inspector toggle), so the overlay alone follows it.
    private(set) var chrome = HoverChrome()
    @ObservationIgnored private var hovered: ObjectIdentifier?
    @ObservationIgnored private var suppressed: ObjectIdentifier?
    @ObservationIgnored private var hiddenAt: ContinuousClock.Instant?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var monitor: Any?

    isolated deinit {
        pending?.cancel()
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    func setChrome(_ region: HoverHelpRegion, _ rect: CGRect) {
        guard region != .stage, chrome[region] != rect else { return }
        chrome[region] = rect
    }

    func enter(_ anchor: HoverAnchor, tip: HoverTip, edge: VerticalEdge, gap: CGFloat, region: HoverHelpRegion) {
        installMonitor()
        let id = ObjectIdentifier(anchor)
        hovered = id
        pending?.cancel()
        guard suppressed != id else { return }
        let recent = hiddenAt.map { ContinuousClock.now - $0 < Self.handoff } ?? false
        if presented != nil || recent {
            present(anchor, tip: tip, edge: edge, gap: gap, region: region)
            return
        }
        pending = Task { [weak self, weak anchor] in
            try? await Task.sleep(for: Self.dwell)
            guard !Task.isCancelled, let self, let anchor, self.hovered == id else { return }
            self.present(anchor, tip: tip, edge: edge, gap: gap, region: region)
        }
    }

    func exit(_ anchor: HoverAnchor) {
        let id = ObjectIdentifier(anchor)
        if hovered == id {
            hovered = nil
            pending?.cancel()
        }
        if suppressed == id { suppressed = nil }
        if presented?.id == id {
            presented = nil
            hiddenAt = .now
        }
    }

    func present(_ anchor: HoverAnchor, tip: HoverTip, edge: VerticalEdge = .bottom, gap: CGFloat = 6, region: HoverHelpRegion = .stage) {
        guard !anchor.rect.isNull else { return }
        let next = Presentation(id: ObjectIdentifier(anchor), tip: tip, anchor: anchor.rect, edge: edge, gap: gap, region: region)
        if presented != next { presented = next }
    }

    /// A click, key or scroll hides the tip at once. It stays hidden until the pointer leaves that view.
    func dismiss() {
        pending?.cancel()
        suppressed = hovered
        hiddenAt = nil
        if presented != nil { presented = nil }
    }

    private func installMonitor() {
        guard monitor == nil else { return }
        // Observes only: every event continues to its normal target, so focus never moves.
        let events: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.dismiss()
            return event
        }
    }
}

private struct HoverHelpModifier: ViewModifier {
    let tip: HoverTip
    let edge: VerticalEdge
    let gap: CGFloat
    @Environment(HoverHelpCenter.self) private var center: HoverHelpCenter?
    @Environment(\.pinnedHoverTip) private var pinned
    @Environment(\.hoverHelpRegion) private var region
    @State private var anchor = HoverAnchor()

    func body(content: Content) -> some View {
        content
            .help(tip.helpText)
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(HoverHelpCenter.space))
            } action: { rect in
                anchor.rect = rect
                if pinned == tip.title { center?.present(anchor, tip: tip, edge: edge, gap: gap, region: region) }
            }
            .onHover { inside in
                guard let center else { return }
                if inside {
                    center.enter(anchor, tip: tip, edge: edge, gap: gap, region: region)
                } else {
                    center.exit(anchor)
                }
            }
            .onDisappear { center?.exit(anchor) }
    }
}

/// Draws the current tip above everything in the window. It never takes hits or focus.
struct HoverHelpOverlay: View {
    let center: HoverHelpCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.snapshotRendering) private var snapshot

    var body: some View {
        let presented = center.presented
        HoverTipLayout(anchor: presented?.anchor ?? .null, edge: presented?.edge ?? .bottom, gap: presented?.gap ?? 6,
                       region: presented?.region ?? .stage, chrome: center.chrome) {
            if let presented {
                let lift: CGFloat = presented.edge == .bottom ? -3 : 3
                HoverTipCard(tip: presented.tip)
                    .id(presented.id)
                    .transition(.asymmetric(insertion: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: lift)),
                                            removal: .identity))
            }
        }
        .animation(snapshot ? nil : .easeOut(duration: 0.14), value: presented?.id)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .ignoresSafeArea()
    }
}

/// Places the card so it never covers a control: inspector tips open to the left of the inspector,
/// top bar tips below the bar, transport tips above the transport, each kept between the bars and
/// left of the inspector. Stage tips sit beside their anchor and flip when that edge has no room.
struct HoverTipLayout: Layout {
    let anchor: CGRect
    let edge: VerticalEdge
    let gap: CGFloat
    var region = HoverHelpRegion.stage
    var chrome = HoverChrome()
    static let margin: CGFloat = 8
    static let maxWidth: CGFloat = 300

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let card = subviews.first, !anchor.isNull else { return }
        let size = card.sizeThatFits(ProposedViewSize(width: min(Self.maxWidth, bounds.width - 2 * Self.margin), height: nil))
        let origin = Self.origin(for: size, anchor: anchor, edge: edge, gap: gap, region: region, chrome: chrome, in: bounds.size)
        card.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), anchor: .topLeading,
                   proposal: ProposedViewSize(size))
    }

    /// The card's top-leading corner in the hover space. Static so snapshot checks can verify it.
    static func origin(
        for size: CGSize, anchor: CGRect, edge: VerticalEdge, gap: CGFloat,
        region: HoverHelpRegion, chrome: HoverChrome, in bounds: CGSize
    ) -> CGPoint {
        let margin = Self.margin
        func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { min(max(value, low), max(low, high)) }
        // Space between the bars, and left of the inspector when it is shown.
        let top = chrome.topBar.isNull ? margin : chrome.topBar.maxY + 8
        let bottom = chrome.transportBar.isNull ? bounds.height - margin : chrome.transportBar.minY - 8
        let right = (chrome.inspector.isNull ? bounds.width : chrome.inspector.minX) - margin
        switch region {
        case .inspector:
            let edgeX = chrome.inspector.isNull ? anchor.minX : chrome.inspector.minX
            return CGPoint(x: max(margin, edgeX - 10 - size.width),
                           y: clamp(anchor.midY - size.height / 2, top, bottom - size.height))
        case .topBar:
            let bar = chrome.topBar.isNull ? anchor : chrome.topBar
            return CGPoint(x: clamp(anchor.midX - size.width / 2, margin, right - size.width), y: bar.maxY + 8)
        case .transportBar:
            let bar = chrome.transportBar.isNull ? anchor : chrome.transportBar
            let y = min(bar.minY, anchor.minY) - max(10, gap) - size.height
            return CGPoint(x: clamp(anchor.midX - size.width / 2, margin, right - size.width), y: max(top, y))
        case .stage:
            let below = anchor.maxY + gap
            let above = anchor.minY - gap - size.height
            let fitsBelow = below + size.height <= bounds.height - margin
            let fitsAbove = above >= margin
            let preferred = edge == .bottom ? (fitsBelow || !fitsAbove ? below : above) : (fitsAbove || !fitsBelow ? above : below)
            return CGPoint(x: clamp(anchor.midX - size.width / 2, margin, bounds.width - margin - size.width),
                           y: clamp(preferred, margin, bounds.height - margin - size.height))
        }
    }
}

private struct HoverTipCard: View {
    let tip: HoverTip

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(tip.title)
                    .font(.callout.weight(.semibold))
                if let shortcut = tip.shortcut {
                    Text(shortcut)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.white.opacity(0.1), in: .rect(cornerRadius: 4))
                        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.white.opacity(0.16)) }
                }
            }
            Text(tip.detail)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.74))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(Color(white: 0.155), in: shape)
        .overlay { shape.strokeBorder(.white.opacity(0.16), lineWidth: 1) }
        .shadow(color: .black.opacity(0.5), radius: 14, y: 6)
        .environment(\.colorScheme, .dark)
    }
}
