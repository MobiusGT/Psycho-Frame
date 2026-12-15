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
struct PillPicker<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let options: [PillOption<Value>]
    var width: CGFloat?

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
        .background(.white.opacity(0.06), in: .capsule)
        .overlay { Capsule().strokeBorder(.white.opacity(0.09)) }
        .frame(width: width)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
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
        configuration.label
            .font(.subheadline.weight(selected ? .semibold : .regular))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(selected ? .primary : .secondary)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 20)
            .background {
                if selected {
                    Capsule()
                        .fill(.white.opacity(configuration.isPressed ? 0.22 : 0.17))
                        .overlay { Capsule().strokeBorder(.white.opacity(0.1)) }
                        .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                } else {
                    Capsule().fill(.white.opacity(configuration.isPressed ? 0.1 : (hovering && isEnabled ? 0.06 : 0)))
                }
            }
            .contentShape(.capsule)
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: selected)
    }
}
