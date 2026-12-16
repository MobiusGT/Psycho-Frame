import SwiftUI

struct PillOption<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    let tip: HoverTip

    var id: Value { value }

    init(_ value: Value, _ title: String, _ tip: HoverTip) {
        self.value = value
        self.title = title
        self.tip = tip
    }
}

/// Segmented control whose options each carry their own hover tip. A native segmented `Picker`
/// shows one tooltip for the whole control, so it cannot explain each mode.
///
/// Three states read apart at a glance on the dark stage: unselected options use bright labels and
/// a hover fill so they look clickable, the selected option is a raised capsule with a white bold
/// label, and a disabled picker dims its whole track and drops every hover effect.
struct PillPicker<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let options: [PillOption<Value>]
    var width: CGFloat?
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let selected = option.value == selection
                Button(option.title) {
                    if !selected { selection = option.value }
                }
                .buttonStyle(PillSegmentStyle(selected: selected))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .hoverHelp(option.tip)
            }
        }
        .padding(2)
        .background(.white.opacity(isEnabled ? 0.07 : 0.03), in: .capsule)
        .overlay { Capsule().strokeBorder(.white.opacity(isEnabled ? 0.11 : 0.05)) }
        .opacity(isEnabled ? 1 : PillStyle.disabledOpacity)
        .frame(width: width)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

enum PillStyle {
    /// Unselected labels stay bright, so an enabled choice never reads as greyed out.
    static let unselectedLabel = 0.86
    static let hoverFill = 0.1
    static let pressedFill = 0.15
    static let selectedFill = 0.24
    /// Applied to the whole picker, track and labels together.
    static let disabledOpacity = 0.35
}

private struct PillSegmentStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        PillSegment(configuration: configuration, selected: selected)
    }
}

private struct PillSegment: View {
    let configuration: ButtonStyleConfiguration
    let selected: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        let hot = hovering && isEnabled
        configuration.label
            .font(.subheadline.weight(selected ? .semibold : .medium))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(.white.opacity(selected || hot ? 1 : PillStyle.unselectedLabel))
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 20)
            .background {
                if selected {
                    Capsule()
                        .fill(.white.opacity(configuration.isPressed && isEnabled ? PillStyle.selectedFill - 0.04 : PillStyle.selectedFill))
                        .overlay {
                            // A brighter top edge reads as a raised segment.
                            Capsule().strokeBorder(
                                LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0.1)],
                                               startPoint: .top, endPoint: .bottom),
                                lineWidth: 1)
                        }
                        .shadow(color: .black.opacity(isEnabled ? 0.35 : 0), radius: 1.5, y: 1)
                } else if isEnabled {
                    Capsule().fill(.white.opacity(configuration.isPressed ? PillStyle.pressedFill : (hovering ? PillStyle.hoverFill : 0)))
                }
            }
            .contentShape(.capsule)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: selected)
            .animation(.easeOut(duration: 0.1), value: hot)
    }
}
