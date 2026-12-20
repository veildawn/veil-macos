import SwiftUI
import VeilProtocol
import VeilUI

/// Capabilities are the user's declarations about an endpoint. Saving
/// rewrites the agent's model entries without contacting the endpoint.
struct CustomModelSettingsSheet: View {
    nonisolated static let levels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
    nonisolated static let startingLevels: Set<String> = ["off", "low", "medium", "high"]

    struct Draft: Identifiable, Equatable {
        let id: String
        var thinking = false
        var levels = CustomModelSettingsSheet.startingLevels
        var values: [String: String] = [:]
        var image = false
        var context = ""
        var maxOutput = ""

        init(id: String, saved: VPCustomModelSettings?) {
            self.id = id
            guard let saved else { return }
            thinking = !saved.efforts.isEmpty
            if thinking { levels = Set(saved.efforts) }
            values = saved.effortValues
            image = saved.imageInput
            context = saved.contextWindow > 0 ? String(saved.contextWindow) : ""
            maxOutput = saved.maxOutputTokens > 0 ? String(saved.maxOutputTokens) : ""
        }

        /// Accepts plain token counts and the usual 128k / 1m shorthand.
        static func tokens(_ text: String) -> Int64?? {
            var digits = text.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: ",", with: "")
            guard !digits.isEmpty else { return .some(nil) }
            var scale: Int64 = 1
            if digits.hasSuffix("k") { scale = 1000; digits.removeLast() }
            else if digits.hasSuffix("m") { scale = 1_000_000; digits.removeLast() }
            guard let number = Int64(digits), number > 0, number <= 100_000_000 / scale else { return nil }
            return .some(number * scale)
        }

        var isValid: Bool {
            guard let window = Self.tokens(context), let output = Self.tokens(maxOutput) else { return false }
            if let window, let output, output > window { return false }
            return !thinking || levels.contains { $0 != "off" }
        }

        var settings: VPCustomModelSettings {
            VPCustomModelSettings.with {
                $0.id = id
                if thinking {
                    $0.efforts = CustomModelSettingsSheet.levels.filter(levels.contains)
                    for level in $0.efforts {
                        let value = values[level]?.trimmingCharacters(in: .whitespaces) ?? ""
                        if !value.isEmpty, value != level { $0.effortValues[level] = value }
                    }
                }
                $0.imageInput = image
                $0.contextWindow = (Self.tokens(context) ?? nil) ?? 0
                $0.maxOutputTokens = (Self.tokens(maxOutput) ?? nil) ?? 0
            }
        }

        var isCustomized: Bool { thinking || image || !context.isEmpty || !maxOutput.isEmpty }
    }

    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance
    let option: VPModelProviderOption
    @State private var drafts: [Draft]
    @State private var expanded: String?
    @State private var filter = ""
    @State private var saving = false
    @State private var failure: String?
    private let original: [Draft]

    init(provider: VPProviderInstance, option: VPModelProviderOption) {
        self.provider = provider
        self.option = option
        let saved = Dictionary(option.custom.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        let ids = provider.models.filter { $0.providerID == option.id }
            .compactMap { Self.upstreamID($0.id, provider: option.id) }
            .filter { seen.insert($0).inserted }
        let drafts = ids.map { Draft(id: $0, saved: saved[$0]) }
        _drafts = State(initialValue: drafts)
        _expanded = State(initialValue: drafts.count == 1 ? drafts.first?.id : nil)
        original = drafts
    }

    /// Pi names a model `provider/id`; DSH uses the JSON pair `["provider","id"]`.
    static func upstreamID(_ model: String, provider: String) -> String? {
        if model.hasPrefix("["), let pair = try? JSONDecoder().decode([String].self, from: Data(model.utf8)) {
            return pair.count == 2 && pair[0] == provider ? pair[1] : nil
        }
        return model.hasPrefix(provider + "/") ? String(model.dropFirst(provider.count + 1)) : nil
    }

    private var visible: [Int] {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return drafts.indices.filter { query.isEmpty || drafts[$0].id.lowercased().contains(query) }
    }

    private var canSave: Bool {
        !saving && host.connection == .connected && drafts != original && drafts.allSatisfy(\.isValid)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                AgentTile(provider.driver, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("providers.models.title").font(.title3.weight(.semibold))
                    Text(verbatim: option.displayName).foregroundStyle(.secondary)
                }
            }
            if drafts.isEmpty {
                Text("providers.models.empty").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                if drafts.count > 8 {
                    TextField("providers.models.filter", text: $filter).textFieldStyle(.roundedBorder)
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visible, id: \.self) { index in
                            row($drafts[index])
                            Divider()
                        }
                    }
                }
                .frame(minHeight: 120, maxHeight: 420)
                .disabled(saving)
            }
            Label("providers.models.help", systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure {
                Text(verbatim: failure).font(.callout).foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !drafts.allSatisfy(\.isValid) {
                Text("providers.models.invalid").font(.callout).foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("action.save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(22)
        .frame(width: 540)
        .interactiveDismissDisabled(saving)
    }

    @ViewBuilder
    private func row(_ draft: Binding<Draft>) -> some View {
        let model = draft.wrappedValue
        let open = expanded == model.id
        VStack(alignment: .leading, spacing: 10) {
            Button {
                expanded = open ? nil : model.id
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundStyle(.secondary)
                    Text(verbatim: model.id).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    if !model.isValid {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VeilTheme.danger)
                    } else if model.isCustomized {
                        Text(verbatim: summary(model)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open { editor(draft) }
        }
        .padding(.vertical, 9)
    }

    private func summary(_ model: Draft) -> String {
        var parts: [String] = []
        if model.thinking {
            parts.append(Self.levels.filter(model.levels.contains).map(VeilLabels.effort).joined(separator: " / "))
        }
        if model.image { parts.append(String(localized: "providers.models.image")) }
        if !model.context.isEmpty { parts.append(model.context) }
        return parts.joined(separator: " · ")
    }

    private func editor(_ draft: Binding<Draft>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("providers.models.thinking", isOn: draft.thinking)
            if draft.wrappedValue.thinking {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        Text("providers.models.level")
                        Text("providers.models.value")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    ForEach(Self.levels, id: \.self) { level in
                        let offered = draft.wrappedValue.levels.contains(level)
                        GridRow {
                            Toggle(VeilLabels.effort(level), isOn: Binding(
                                get: { offered },
                                set: { on in
                                    if on { draft.wrappedValue.levels.insert(level) }
                                    else { draft.wrappedValue.levels.remove(level) }
                                }))
                                .toggleStyle(.checkbox)
                                .frame(minWidth: 120, alignment: .leading)
                            TextField(level == "off" ? String(localized: "providers.models.offHint") : level,
                                      text: Binding(get: { draft.wrappedValue.values[level] ?? "" },
                                                    set: { draft.wrappedValue.values[level] = $0 }))
                                .font(.system(size: 12, design: .monospaced))
                                .disabled(!offered)
                        }
                    }
                }
                .padding(.leading, 20)
            }
            Toggle("providers.models.image", isOn: draft.image)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("providers.models.context")
                    TextField("providers.models.tokensHint", text: draft.context).frame(width: 150)
                    Text("providers.models.tokens").foregroundStyle(.secondary)
                }
                GridRow {
                    Text("providers.models.maxOutput")
                    TextField("providers.models.tokensHint", text: draft.maxOutput).frame(width: 150)
                    Text("providers.models.tokens").foregroundStyle(.secondary)
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(.leading, 18)
        .padding(.bottom, 4)
    }

    private func save() {
        guard canSave else { return }
        saving = true
        failure = nil
        // Keep declarations for models that are not in the current catalog.
        let listed = Set(drafts.map(\.id))
        var config = option.custom
        config.models = option.custom.models.filter { !listed.contains($0.id) }
            + drafts.filter(\.isCustomized).map(\.settings)
        Task {
            defer { saving = false }
            do {
                _ = try await host.setProviderAPIKey(instance: provider.id, apiKey: "", modelProvider: option.id,
                                                     custom: config, editingCustom: true, modelSettingsOnly: true)
                dismiss()
            } catch let error as VPRemoteError {
                switch error.error.args["field"] ?? error.error.args["reason"] {
                case "model_settings": failure = String(localized: "providers.models.invalid")
                case "models_config": failure = String(localized: "providers.custom.badConfig")
                default: failure = ErrorText.describe(error.error)
                }
            } catch {
                failure = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}
