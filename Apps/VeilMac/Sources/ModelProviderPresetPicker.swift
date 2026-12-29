import SwiftUI
import VeilUI

struct ModelProviderPresetPicker: View {
    @Binding var selection: String
    let plans: [ModelProviderPreset]
    let modelAPIs: [ModelProviderPreset]
    let platforms: [ModelProviderPreset]
    @State private var presented = false

    var body: some View {
        let name = ModelProviderPreset.all.first { $0.slug == selection }?.name
            ?? String(localized: "providers.custom.preset.custom")
        Button { presented.toggle() } label: {
            HStack(spacing: 8) {
                ModelProviderIcon(id: selection, size: 21)
                Text(verbatim: name)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(Text("providers.custom.preset"))
        .accessibilityValue(Text(verbatim: name))
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            ProviderChoices(selection: selection, groups: [
                .init(title: "providers.custom.preset.codingPlans", presets: plans),
                .init(title: "providers.custom.preset.modelAPIs", presets: modelAPIs),
                .init(title: "providers.custom.preset.platforms", presets: platforms)
            ]) { tag in
                presented = false
                if let tag { selection = tag }
            }
        }
    }
}

private struct ProviderChoices: View {
    struct PresetGroup {
        let title: LocalizedStringKey
        let presets: [ModelProviderPreset]
    }

    let selection: String
    let groups: [PresetGroup]
    let finish: (String?) -> Void

    private let rowHeight: CGFloat = 32
    @State private var query = ""
    @State private var highlight: String?

    private var matches: [PresetGroup] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return groups.compactMap { group in
            let presets = group.presets.filter {
                term.isEmpty || $0.name.localizedStandardContains(term) || $0.slug.localizedStandardContains(term)
            }
            return presets.isEmpty ? nil : PresetGroup(title: group.title, presets: presets)
        }
    }

    var body: some View {
        let sections = matches
        let tags = sections.flatMap { $0.presets.map(\.slug) }
        let target = highlight ?? (query.isEmpty ? selection : tags.first)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                PickerSearchField(
                    text: $query,
                    move: { move($0, tags: tags) },
                    submit: { if let target { finish(target) } },
                    cancel: { finish(nil) },
                    placeholder: String(localized: "providers.panel.apikey_search")
                )
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text("picker.search.clear"))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .padding(10)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {
                        ForEach(sections.indices, id: \.self) { index in
                            Section {
                                ForEach(sections[index].presets) { preset in
                                    row(preset.slug, name: preset.name)
                                }
                            } header: {
                                Text(sections[index].title)
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                                    .background(VeilTheme.surfaceRaised)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                }
                .frame(height: rowHeight * 9)
                .overlay {
                    if tags.isEmpty { Text("providers.panel.no_matches").foregroundStyle(.secondary) }
                }
                .onChange(of: query, initial: true) {
                    highlight = query.isEmpty ? nil : tags.first
                    if query.isEmpty {
                        let initial = selection == ModelProviderPreset.customTag ? tags.first : selection
                        if let initial { proxy.scrollTo(initial, anchor: .center) }
                    }
                }
                .onChange(of: highlight) {
                    if let highlight { proxy.scrollTo(highlight, anchor: .center) }
                }
            }
            Divider().padding(.horizontal, 12)
            row(ModelProviderPreset.customTag, name: String(localized: "providers.custom.preset.custom"))
                .padding(6)
        }
        .controlSize(.regular)
        .frame(width: 356)
        .background(VeilTheme.surfaceRaised)
    }

    private func move(_ delta: Int, tags: [String]) {
        let choices = tags + [ModelProviderPreset.customTag]
        let index = choices.firstIndex(of: highlight ?? selection) ?? 0
        highlight = choices[min(max(index + delta, 0), choices.count - 1)]
    }

    private func row(_ tag: String, name: String) -> some View {
        Button { finish(tag) } label: {
            HStack(spacing: 9) {
                ModelProviderIcon(id: tag, size: 22)
                Text(verbatim: name).lineLimit(1)
                Spacer(minLength: 4)
                if tag == selection {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(PickerRowStyle(highlighted: tag == highlight))
        .accessibilityAddTraits(tag == selection ? .isSelected : [])
    }
}
