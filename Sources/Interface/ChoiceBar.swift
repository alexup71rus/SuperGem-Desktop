import SwiftUI

/// A single glass surface for a group of mutually exclusive pages.
struct ChoiceBar<Choice: Hashable, Content: View>: View {
    let title: String
    let choices: [Choice]
    @Binding var selection: Choice
    var compact = false
    @ViewBuilder let content: (Choice) -> Content
    @Namespace private var indicator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered: Choice?
    @FocusState private var focused: Choice?

    @ViewBuilder var body: some View {
        if #available(macOS 26, *) {
            if solid {
                controls.background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                    .overlay(Capsule().strokeBorder(.primary.opacity(0.17)))
            } else {
                controls.glassEffect(.regular, in: Capsule())
            }
        } else {
            Picker(title, selection: $selection) {
                ForEach(choices, id: \.self) { value in content(value).tag(value) }
            }
            .labelsHidden().pickerStyle(.segmented)
        }
    }

    private var controls: some View {
        HStack(spacing: 2) {
            ForEach(choices, id: \.self) { value in
                let active = selection == value
                Button {
                    selection = value
                } label: {
                    content(value)
                        .font(.system(size: compact ? 12 : 13, weight: active ? .semibold : .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: compact ? 26 : 31)
                        .foregroundStyle(Color.primary.opacity(active || hovered == value || contrast == .increased ? 1 : 0.76))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focused($focused, equals: value)
                .background {
                    if active {
                        Capsule().fill(.primary.opacity(contrast == .increased ? 0.26 : 0.16))
                            .matchedGeometryEffect(id: "selection", in: indicator)
                    } else if hovered == value {
                        Capsule().fill(.primary.opacity(0.05))
                    }
                }
                .onHover { inside in
                    if inside { hovered = value }
                    else if hovered == value { hovered = nil }
                }
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(4)
        .animation(reduceMotion ? nil : .snappy(duration: 0.23), value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .onChange(of: selection) { _, value in
            if focused != nil { focused = value }
        }
        .onMoveCommand { direction in
            guard let index = choices.firstIndex(of: selection) else { return }
            if direction == .left, index > choices.startIndex { selection = choices[index - 1] }
            if direction == .right, index + 1 < choices.endIndex { selection = choices[index + 1] }
        }
    }
}
