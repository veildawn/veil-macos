import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct ProviderModelsList: View {
    let scope: ModelProviderScope
    let option: VPModelProviderOption
    let ids: [String]
    @State private var filter = ""

    private var visible: [String] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        return ids.count <= 6 || query.isEmpty ? ids : ids.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("agents.models \(ids.count)").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                if ids.count > 6 {
                    TextField("providers.models.filter", text: $filter)
                        .textFieldStyle(.roundedBorder).frame(width: 180)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(VeilTheme.surface)
            if visible.isEmpty {
                Text(ids.isEmpty ? "providers.models.empty" : "providers.panel.no_matches")
                    .font(.callout).foregroundStyle(.secondary).padding(12)
            } else if ids.count > 6 {
                ScrollView { rows }.frame(height: 244)
            } else {
                rows
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(VeilTheme.border))
    }

    private var rows: some View {
        LazyVStack(spacing: 0) {
            ForEach(visible, id: \.self) { id in
                Divider()
                HStack(spacing: 10) {
                    Text(verbatim: id).lineLimit(1).truncationMode(.middle).help(id)
                    Spacer(minLength: 4)
                    if option.custom.apis(for: id) != nil {
                        ModelProtocolLabel(option.custom, model: id)
                    }
                    ModelCapabilitiesSummary(model: ModelCapabilities(id: id, custom: option.custom))
                    ModelSettingsButton(scope: scope, option: option, modelID: id)
                }
                .padding(.horizontal, 12).frame(height: 39)
            }
        }
    }
}

struct ModelCapabilitiesSummary: View {
    let model: ModelCapabilities

    var body: some View {
        if let settings = model.effective {
            HStack(spacing: 8) {
                if !settings.efforts.isEmpty {
                    Image(systemName: "brain").help("providers.models.thinking")
                }
                if settings.imageInput {
                    Image(systemName: "photo").help("providers.models.image")
                }
                if settings.contextWindow > 0 {
                    Text(verbatim: TokenFormat.compact(UInt64(settings.contextWindow)))
                        .monospacedDigit().help("providers.models.context")
                }
                if model.isCustomized {
                    Text("providers.custom.kind").foregroundStyle(VeilTheme.accent)
                } else if let preset = model.preset {
                    Text("models.parameters.builtin").help(Text("providers.models.preset \(preset.source)"))
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize()
        }
    }
}

struct ModelSettingsButton: View {
    let scope: ModelProviderScope
    let option: VPModelProviderOption
    let modelID: String
    private struct Editor: Identifiable {
        let id: String
        let scope: ModelProviderScope
        let option: VPModelProviderOption
    }

    @State private var editor: Editor?

    var body: some View {
        Button {
            editor = Editor(id: modelID, scope: scope, option: option)
        } label: {
            Label("models.parameters.open", systemImage: "slider.horizontal.3")
        }
        .fixedSize()
        .sheet(item: $editor) { item in
            CustomModelSettingsSheet(scope: item.scope, option: item.option, modelID: item.id)
        }
    }
}

struct ModelProtocolLabel: View {
    let apis: [String]?
    let pinned: Bool

    init(apis: [String]?, pinned: Bool) {
        self.apis = apis
        self.pinned = pinned
    }

    init(_ custom: VPCustomModelProvider, model: String) {
        apis = custom.apis(for: model)?.filter(custom.availableAPIs.contains)
        pinned = custom.modelApiOverrides[model] != nil
    }

    var body: some View {
        HStack(spacing: 4) {
            if pinned { Image(systemName: "pin.fill").imageScale(.small) }
            if let apis {
                if apis.isEmpty {
                    Text("providers.routing.unsupported")
                } else {
                    // A native macOS Menu extracts only its first Text label.
                    Text(verbatim: apis.map(Self.shortName).joined(separator: " · "))
                }
            } else {
                Text("providers.routing.auto")
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(pinned ? VeilTheme.accent : VeilTheme.secondaryText)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
        .fixedSize()
    }

    private static func shortName(_ api: String) -> String {
        switch api {
        case VPCustomModelProvider.messagesAPI: "Messages"
        case VPCustomModelProvider.responsesAPI: "Responses"
        default: "Chat"
        }
    }
}
