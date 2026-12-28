import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

extension ACPProfile {
    // DSH accepts initialize and session/new even without credentials.
    public static let dsh = ACPProfile(cli: .init("dsh"), arguments: ["--profile", "acp"], steering: .bridge, commandBridge: true, extensions: .dsh,
                                       // DSH exposes its permission presets through a process environment
                                       // variable instead of ACP's session mode list. Veil handles the
                                       // permission requests for the supervised mode and lets DSH run
                                       // without its sandbox in full access mode.
                                       sessionModes: [:], approvesEverything: [.fullAccess], resume: true, imageInput: false,
                                       usageReporting: true, compaction: true, loginTargetKind: .modelProvider, probeModelOptions: true,
                                       isolation: AgentIsolation("0.3.0-rc.2", ".dsh/skills", homeDirectories: [".dsh"],
                                                                 homePathVariables: ["DSH_HOME": ".dsh"]),
                                       apiKeySupport: .modelProviders(environmentVariables: [DSHDriver.official: DSHDriver.key], logoutArguments: []))
}

/// The ACP profile accepts session/new without any credentials. Only offer
/// routes configured for this instance, even when DSH advertises a default.
public struct DSHDriver: ProviderDriver {
    static let official = "deepseek-official"
    static let key = "DEEPSEEK_API_KEY"
    public var kind: String { ACPProfile.dsh.kind }
    public init() {}

    /// DSH reads this once while the ACP process starts. Keep the mapping in
    /// the driver so a full-access session gets DSH's actual unrestricted
    /// sandbox together with Veil's ACP permission handling.
    static func permissionMode(_ runtimeMode: RuntimeMode) -> String {
        runtimeMode == .fullAccess ? "danger-full-access" : "workspace-write"
    }

    public var declaredCapabilities: Capabilities { ACPProfile.dsh.capabilities }
    public var descriptor: DriverDescriptor {
        var descriptor = ACPProfile.dsh.descriptor
        descriptor.supportsPassiveLoginCheck = true
        return descriptor
    }

    struct Routes {
        var profile = ACPProfile.dsh
        let providers: [ModelProviderBinding]
        let groups: [ACPModelRoutes.Group]
        let officialEnabled: Bool
        var configured: Bool { officialEnabled || !providers.isEmpty }

        init(_ environment: inout [String: String]) throws {
            let custom = try ModelProviderBinding.take(from: &environment)
            officialEnabled = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            providers = custom.filter { environment[$0.variable]?.isEmpty == false && !$0.modelIDs.isEmpty }
            groups = try profile.modelRoutes.groups(for: providers) { provider, model in
                let data = try JSONSerialization.data(withJSONObject: [provider, model], options: .withoutEscapingSlashes)
                return String(decoding: data, as: UTF8.self)
            }
            profile.modelProviders = [ModelProviderOption(id: official, displayName: "DeepSeek", apiKeyEnvVar: key, isOfficial: true)]
                + custom.map(\.option)
            // The profile sends images only when a route declares a vision
            // model; DSH refuses them for a model that takes text alone.
            profile.imageInput = providers.contains { provider in
                let settings = provider.settings
                return provider.modelIDs.contains { settings[$0]?.imageInput == true }
            }
        }

        // JSON is valid Cordis YAML. Never interpolate model IDs into YAML
        // expressions or put credentials in the patch or process arguments.
        func patch(bridge: Bool = false) throws -> Data {
            var routes: [String: Any] = [:]
            for (routeID, provider) in groups {
                let settings = provider.settings
                routes[routeID] = [
                    "apiKeyEnv": provider.variable, "api": provider.config.api,
                    "baseURL": provider.piBaseURL(profile.providerRelays[provider.id]?.baseURL),
                    "models": provider.modelIDs.map { ModelProviderBinding.dshModel($0, settings[$0]) },
                ] as [String: Any]
            }
            var rows: [[String: Any]] = providers.isEmpty ? [] : [["id": "llm-pi-ai", "config": ["providers": routes]]]
            if !officialEnabled, let first = providers.first, let model = first.modelIDs.first {
                let routeID = groups.first { $0.provider.id == first.id && $0.provider.modelIDs.contains(model) }?.routeID ?? first.id
                rows.append(["id": "acp", "config": ["provider": routeID, "model": model]])
                rows.append(["id": "llm-deepseek", "disabled": true])
                rows.append(["id": "llm-deepseek-account", "disabled": true])
            }
            if bridge { rows.append(["insert": [["id": "veil-steer", "name": "./steer.mjs"]]]) }
            return try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys, .withoutEscapingSlashes])
        }

        func launch<T>(bridge: Bool = false, _ body: (ACPDriver) async throws -> T) async throws -> T {
            guard configured else { throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": profile.kind]) }
            guard bridge || !providers.isEmpty else { return try await body(ACPDriver(profile)) }
            // Per-launch files keep concurrent catalog previews and running
            // worktrees independent. DSH reads the patch once before initialize.
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-dsh-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = directory.appendingPathComponent("routes.yml")
            if bridge {
                try DSHDriver.sessionPlugin.write(to: directory.appendingPathComponent("steer.mjs"), atomically: true, encoding: .utf8)
            }
            try patch(bridge: bridge).write(to: file, options: .withoutOverwriting)
            var launch = profile
            launch.arguments += ["--patch", file.path]
            return try await body(ACPDriver(launch))
        }
    }

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        var env = context.environment
        guard let routes = try? Routes(&env) else {
            return ProbeResult(state: .error, capabilities: ACPProfile.dsh.capabilities, error: DomainError(VPErrorCode.isolationFailed))
        }
        let capabilities = routes.profile.capabilities
        switch await probeStandardCLI(context, capabilities: capabilities, environment: env) {
        case .failed(let result): return result
        case .ready(let cli):
            let error = DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind, "need": "model_provider"],
                                    recovery: [.runSetup(instance: context.instanceID, driver: kind)])
            return ProbeResult(state: routes.configured ? .ready : .notLoggedIn, version: cli.version.description,
                               executablePath: cli.path, capabilities: capabilities, error: routes.configured ? nil : error)
        }
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        var request = request
        request.environment["DSH_PERMISSION_MODE"] = Self.permissionMode(request.runtimeMode)
        var routes = try Routes(&request.environment)
        routes.profile.providerRelays = try ProviderRelay.start(for: routes.providers, environment: &request.environment)
        return try await routes.launch(bridge: true) { try await $0.openSession(request) }
    }

    public func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
        do {
            var context = context
            let routes = try Routes(&context.environment)
            return try await routes.launch(bridge: true) { await $0.harvestCatalog(context) }
        } catch let failure as ProviderFailure {
            return HarvestResult(models: [], error: failure.error)
        } catch {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.isolationFailed))
        }
    }
}

extension DSHDriver {
    /// The ACP profile labels native tools as "other". Only classify known input
    /// shapes for display, leaving permission requests on their original path.
    static func displayKind(_ call: JSONValue) -> String? {
        guard call["kind"]?.string == "other", let input = call["rawInput"],
              input["ServerName"] == nil, input["ToolName"] == nil else { return nil }
        if call["title"]?.string == "bash", input["command"]?.string?.isEmpty == false { return "execute" }
        guard input["file_path"]?.string?.isEmpty == false else { return nil }
        switch call["title"]?.string {
        case "read": return "read"
        case "edit", "write": return "edit"
        default: return nil
        }
    }

    /// A single apply_patch can change several files. Only unprefixed headers
    /// delimit files; a header inside added/removed source is a regular line.
    static func patchChanges(_ call: JSONValue, workspace: String) -> [FileChangeRecord]? {
        guard call["kind"]?.string == "other", call["title"]?.string == "apply_patch",
              let patch = call["rawInput"]?["input"]?.string else { return nil }
        let lines = patch.split(whereSeparator: \.isNewline)
        guard lines.first == "*** Begin Patch", lines.last == "*** End Patch" else { return nil }
        var files: [FileChangeRecord] = []
        var bodies = [[Substring]]()
        for line in lines.dropFirst().dropLast() {
            if let header = line.prefixMatch(of: /\*\*\* (Add File|Update File|Delete File|Move to):\s+/) {
                let path = String(line[header.range.upperBound...]).trimmingCharacters(in: .whitespaces)
                guard !path.isEmpty else { return nil }
                let relative = ACPMapping.relative(path, workspace)
                if header.1 == "Move to" {
                    guard let from = files.last, from.kind == .modify else { return nil }
                    files[files.count - 1] = FileChangeRecord(path: relative, kind: .move, movedFrom: from.path)
                } else {
                    let kind: FileChangeKind = header.1 == "Add File" ? .add : (header.1 == "Delete File" ? .delete : .modify)
                    files.append(FileChangeRecord(path: relative, kind: kind))
                    bodies.append([])
                }
            } else if let index = files.indices.last {
                bodies[index].append(line)
                if line.first == "+" { files[index].additions = (files[index].additions ?? 0) + 1 }
                if line.first == "-" { files[index].deletions = (files[index].deletions ?? 0) + 1 }
            }
        }
        return files.isEmpty ? nil : zip(files, bodies).map { $0.previewing($1.joined(separator: "\n")) }
    }

    /// A failed command can still have a completed ACP status.
    static func exitCode(_ output: String?) -> Int32? {
        guard let last = output?.split(separator: "\n").last,
              let match = last.wholeMatch(of: /\[exit code: (-?[0-9]+)\]/) else { return nil }
        return Int32(match.1)
    }

    /// Unwrap only a file result with consecutive line numbers. Remove transport
    /// markup before applying the preview limit so long files still start at code.
    static func readSource(_ output: String) -> String {
        guard let header = output.firstMatch(of: /^<path>[^\r\n]+<\/path>\n<type>file<\/type>\n<content>\n/),
              let footer = output.firstMatch(of: /\n\n\(End of file - total [0-9]+ lines?\)\n<\/content>\s*$/),
              header.range.upperBound <= footer.range.lowerBound else { return output }
        let body = output[header.range.upperBound..<footer.range.lowerBound]
        var lines: [Substring] = []
        var next: Int?
        for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let prefix = line.prefixMatch(of: /([0-9]+):\x20/),
                  let number = Int(prefix.1), number > 0, number < Int.max,
                  next == nil || number == next else { return output }
            next = number + 1
            lines.append(line[prefix.range.upperBound...])
        }
        return lines.joined(separator: "\n")
    }
}

extension ModelProviderBinding {
    /// DSH offers exactly the declared levels. An empty `off` sends no parameter.
    static func dshModel(_ id: String, _ settings: CustomModelSettings?) -> [String: Any] {
        var model: [String: Any] = ["id": id]
        guard let settings else { return model }
        if !settings.efforts.isEmpty {
            model["reasoningEfforts"] = Dictionary(uniqueKeysWithValues: settings.efforts.map { level -> (String, Any) in
                (level, settings.effortValues[level] ?? (level == "off" ? NSNull() as Any : level))
            })
        }
        if settings.imageInput { model["input"] = ["text", "image"] }
        if let window = settings.contextWindow { model["contextWindow"] = window }
        if let tokens = settings.maxOutputTokens { model["maxTokens"] = tokens }
        return model
    }
}
