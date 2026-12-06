import ApolloMixerKit
import SwiftUI

/// A UAD plugin's own panel: the device's controls mapped to parameters by name (`PluginPanels`).
/// Parameters that aren't on the panel are shown as a grid below it.
struct PluginPanelView: View {
    let binding: PanelBinding
    let parameters: [PluginParameter]

    private var tint: Color {
        switch binding.id {
        case "1176": Color(red: 0.55, green: 0.78, blue: 0.98)
        case "la2a": Color(red: 0.98, green: 0.62, blue: 0.35)
        case "eqp1a": Color(red: 0.56, green: 0.86, blue: 0.62)
        default: Theme.accent
        }
    }

    var body: some View {
        let byIndex = Dictionary(uniqueKeysWithValues: parameters.map { ($0.index, $0) })
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                faceplate(byIndex)
                extras(byIndex)
            }
            .padding(14)
        }
    }

    private func faceplate(_ byIndex: [Int: PluginParameter]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Capsule().fill(tint).frame(width: 18, height: 3)
                Text(binding.title.uppercased())
                    .font(.system(size: 10, weight: .heavy))
                    .tracking(2)
                    .foregroundStyle(tint)
            }
            // Sections in a row; whatever doesn't fit by width goes to the next line.
            FlowLayout(spacing: 10) {
                ForEach(binding.sections) { section in
                    PanelSectionView(section: section, byIndex: byIndex, tint: tint)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(LinearGradient(colors: [Color(white: 0.24), Color(white: 0.18)], startPoint: .top, endPoint: .bottom))
        )
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(tint.opacity(0.25)))
    }

    @ViewBuilder
    private func extras(_ byIndex: [Int: PluginParameter]) -> some View {
        let rest = binding.extras.compactMap { byIndex[$0] }
        if !rest.isEmpty {
            let groups = ParameterGrouping.group(rest.map { ($0.index, $0.name) })
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(text: String(localized: "MORE PARAMETERS"))
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        if !group.title.isEmpty {
                            SectionLabel(text: group.title.uppercased())
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96, maximum: 140), spacing: 8)], alignment: .leading, spacing: 8) {
                            ForEach(group.items, id: \.index) { item in
                                if let parameter = byIndex[item.index] {
                                    ParameterCell(parameter: parameter, label: item.label)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// "Rows" layout: items left to right, wrapping to a new line by width.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [(items: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], width: CGFloat, height: CGFloat)] = []
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if let last = rows.last, !last.items.isEmpty, last.width + spacing + size.width <= width {
                rows[rows.count - 1] = (last.items + [index], last.width + spacing + size.width, max(last.height, size.height))
            } else {
                rows.append(([index], size.width, size.height))
            }
        }
        return rows
    }
}

private struct PanelSectionView: View {
    let section: PanelBinding.Section
    let byIndex: [Int: PluginParameter]
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !section.title.isEmpty {
                Text(section.title.uppercased())
                    .font(.system(size: 9, weight: .bold))
                    .tracking(1)
                    .foregroundStyle(Theme.label)
            }
            HStack(alignment: .top, spacing: 14) {
                ForEach(section.items) { item in
                    if let parameter = byIndex[item.index] {
                        PanelControlView(item: item, parameter: parameter, tint: tint)
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.22)))
        .fixedSize()
    }
}

/// A single panel control. Its look depends on the parameter: continuous — a knob, stepped — buttons or a menu.
struct PanelControlView: View {
    @Environment(AppModel.self) private var app
    let item: PanelBinding.Item
    let parameter: PluginParameter
    let tint: Color

    var body: some View {
        VStack(spacing: 6) {
            Text(item.label.uppercased())
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Theme.label)
                .lineLimit(1)
                .help(parameter.name)
            control
            if parameter.choices.isEmpty {
                Text(parameter.text.trimmingCharacters(in: .whitespaces))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .frame(minWidth: 50)
            }
        }
        .agentTouch(parameter.path + "/")
    }

    @ViewBuilder
    private var control: some View {
        let mixer = app.mixer
        let choices = parameter.choices.map { $0.trimmingCharacters(in: .whitespaces) }
        let current = parameter.choiceIndex ?? 0
        if choices.isEmpty {
            let size: CGFloat = item.style == .large ? 66 : 46
            Knob(
                value: parameter.normalized,
                size: size,
                tint: tint,
                onBegin: { mixer.beginParameterTouch(parameter.path) },
                onEnd: { mixer.endParameterTouch(parameter.path) }
            ) { value in
                mixer.setParameterValue(parameter.path, normalized: value)
            }
            .frame(width: 70, height: size)
            .help("Drag up/down, ⌥ for finer control")
        } else if choices.count == 2, item.style != .buttons {
            let on = current == 1
            ChipToggle(title: choices[current], isOn: on, tint: tint) {
                mixer.setPluginParameter(parameter.path, normalized: on ? 0 : 1)
            }
            .frame(width: 80)
        } else if item.style == .buttons || choices.count <= 5 {
            // A row of buttons, like the switches on a device; more than five go on two rows.
            let columns = Array(repeating: GridItem(.fixed(48), spacing: 4), count: min(choices.count, choices.count > 5 ? 4 : 5))
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(Array(choices.enumerated()), id: \.offset) { choice in
                    ChipToggle(title: choice.element, isOn: choice.offset == current, tint: tint) {
                        mixer.setPluginParameter(parameter.path, normalized: PluginParameter.normalized(choice: choice.offset, count: choices.count))
                    }
                }
            }
            .fixedSize()
        } else {
            Menu {
                ForEach(Array(choices.enumerated()), id: \.offset) { choice in
                    Button {
                        mixer.setPluginParameter(parameter.path, normalized: PluginParameter.normalized(choice: choice.offset, count: choices.count))
                    } label: {
                        if choice.offset == current {
                            Label(choice.element, systemImage: "checkmark")
                        } else {
                            Text(choice.element)
                        }
                    }
                }
            } label: {
                Text(choices[current]).font(.system(size: 10))
            }
            .menuStyle(.borderlessButton)
            .frame(width: 110)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 4).fill(Theme.well))
        }
    }
}
