import VeilEngine
import VeilToolchain

extension ACPProfile {
    /// WorkBuddy Code's standalone CLI is published as CodeBuddy Code. Its
    /// --acp transport uses one project per process and resumes via session/load.
    public static let workbuddy: ACPProfile = {
        let cli = DriverCLI("workbuddy")
        let login = ACPBrowserLogin(defaultTarget: "mainland-cn", routes: [
            "mainland-cn": .init(site: "codebuddy.cn", method: "internal"),
            "global": .init(site: "codebuddy.ai", method: "external"),
        ])
        var profile = ACPProfile(
            cli: cli, arguments: ProviderManifest.workBuddyArguments, steering: .workBuddy,
            sessionModes: [.supervised: "default", .autoAcceptEdits: "acceptEdits", .auto: "auto", .fullAccess: "fullAccess"],
            approvesEverything: [], resume: true, imageInput: true, usageReporting: true, compaction: true,
            usageFetcher: { try await WorkBuddyAccountUsage.fetch($0) },
            accountLoginTargets: login.routes.mapValues(\.site), loginTargetKind: .region,
            isolation: AgentIsolation(cli.minimumVersion.description, ".codebuddy/skills",
                                      skillImportDirectories: [".agents/skills"],
                                      homeDirectories: [".codebuddy", ".codebuddy/auth"],
                                      homePathVariables: ["CODEBUDDY_CONFIG_DIR": ".codebuddy",
                                                          "CODEBUDDY_AUTH_FILE_PATH": ".codebuddy/auth/session.info"],
                                      // A warm CLI can answer session/new from an old account
                                      // catalog and only publish the current one seconds later.
                                      staticVariables: ["DISABLE_AUTOUPDATER": "1", "CODEBUDDY_DISABLE_PRODUCT_CACHE": "1"]),
            apiKeySupport: .environmentVariable("CODEBUDDY_API_KEY"))
        profile.browserLogin = login
        profile.transport.startupRefresh = WorkBuddySessionFile.startupRefresh
        // Live sessions publish commands. A missing list alone doesn't warrant
        // another credential-mutating launch on a periodic probe.
        profile.transport.retryMissingCommands = false
        // A generic -32000 during refresh doesn't establish that the account
        // is signed out. Keep explicit authentication errors authoritative.
        profile.extensions.isTransientCatalogError = { error in
            guard error.code == -32000, error.data?["category"] != "auth",
                  ProviderFailureClassifier.declaredKind(error.data) == nil else { return false }
            let text = ProviderFailureClassifier.text(message: error.message, data: error.data).lowercased()
            guard !text.contains("session has been revoked"), !ProviderFailureClassifier.isAuthentication(text) else { return false }
            return text.contains("session site mismatch") || text.contains("status code 401")
        }
        profile.apiKeyEnvironment = ["CODEBUDDY_INTERNET_ENVIRONMENT": "internal"]
        // The international service selects a different catalog for CodeBuddy,
        // the standalone CLI's default application name. Keep its own version.
        profile.extensions.sessionEnvironment = { instance, env in
            guard env["CLIENT_INFO_APPLICATION_NAME"] == nil,
                  WorkBuddyAccountUsage.isInternational(instance, environment: env) else { return env }
            var result = env
            result["CLIENT_INFO_APPLICATION_NAME"] = "WorkBuddy"
            return result
        }
        profile.extensions.catalogSnapshot = { instance, env in
            let membership = await WorkBuddyAccountUsage.internationalMembership(instance, environment: env)
            return WorkBuddyCatalog.snapshot(environment: env, membership: membership)
        }
        profile.extensions.modelLoad = { models in
            var result: [String: String] = [:]
            for (region, group) in Dictionary(grouping: models, by: { $0.loadRegion ?? .mainland }) {
                let levels = await WorkBuddyCatalog.load(group.map(\.id), region: region)
                result.merge(levels) { _, latest in latest }
            }
            return result
        }
        profile.extensions.readModelMetadata = { entry, model in
            model.creditMultiplier = WorkBuddyCatalog.creditMultiplier(entry["_meta"]?["credits"])
            if model.creditMultiplier == 0 { model.freeAccess = .free }
            guard let metadata = entry["_meta"], metadata["supportsReasoning"] == false || metadata["effortOptions"]?.array != nil else { return }
            model.effortOptionsKnown = true
            model.efforts = metadata["supportsReasoning"] == false ? [] : ACPMapping.values(metadata["effortOptions"])
            if let preferred = model.defaultEffort, !model.efforts.contains(preferred) { model.defaultEffort = nil }
        }
        // The CLI emits both camelCase and OpenAI copies of the same usage.
        // Only the camelCase report belongs to Veil's accounting stream.
        profile.extensions.usageFromUpdate = { update in
            guard let usage = update["_meta"]?["usage"], usage["inputTokens"] != nil else { return nil }
            return ACPMapping.usage(usage)
        }
        return profile
    }()
}
