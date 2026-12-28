import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders

extension HostContext {
    // Reserve the instance across async credential checks, CLI launches and commits.
    private func reserveCredentials(_ id: InstanceID) throws {
        guard changingCredentials.withLock({ $0.insert(id).inserted }) else {
            throw DomainError(VPErrorCode.setupAlreadyRunning, ["instance": id.rawValue])
        }
    }

    private func releaseCredentials(_ id: InstanceID) {
        changingCredentials.withLock { _ = $0.remove(id) }
    }

    private func requireUnboundInstance(_ id: InstanceID) async throws {
        guard !(await library.hasLinkedProvider(id)) else {
            throw DomainError(VPErrorCode.providerUnsupported)
        }
    }

    func withCredentialChange<T>(_ raw: String, updatingCLI: Bool = false, _ change: () async throws -> T) async throws -> T {
        let id: InstanceID = try Self.id(raw, "instance_id")
        guard let kind = await processor.read({ $0.instances[id]?.driver }),
              drivers[kind]?.descriptor.exclusiveProviderAPI != nil else { return try await change() }
        try reserveCredentials(id)
        defer { releaseCredentials(id) }
        if !updatingCLI { try await requireUnboundInstance(id) }
        return try await change()
    }

    func changeSharedProvider(_ request: VPSharedProviderChangeRequest, command: String) async throws -> VPAgentLibrary {
        guard let change = try await library.prepareSharedChange(request, command: command) else {
            let records = Array(await instanceMap().values)
            return withBuiltinMCP(await library.list(records), records: records)
        }

        // A catalog fetch happens once. Check every affected adapter against
        // that same snapshot before publishing a change to any of them.
        var reserved: [InstanceID] = []
        defer { for id in reserved { releaseCredentials(id) } }
        var updated: [InstanceRecord] = []
        for raw in change.affected.sorted() {
            let id: InstanceID = try Self.id(raw, "instance_id")
            guard var record = await processor.read({ $0.instances[id] }),
                  let driver = drivers[record.driver], driver.descriptor.supportsCustomModelProviders,
                  let entry = change.entry else { throw DomainError(VPErrorCode.providerUnsupported) }
            if request.action != .unlink {
                let api = entry.provider.config.api
                if let required = driver.descriptor.exclusiveProviderAPI {
                    guard api == required, !entry.provider.config.skipCertificateVerification else {
                        throw DomainError(VPErrorCode.providerUnsupported)
                    }
                } else if api == VPCustomModelProvider.messagesAPI {
                    throw DomainError(VPErrorCode.providerUnsupported)
                }
            }
            if driver.descriptor.exclusiveProviderAPI != nil {
                try reserveCredentials(id)
                reserved.append(id)
                guard let latest = await processor.read({ $0.instances[id] }) else { throw DomainError(VPErrorCode.providerNotFound) }
                record = latest
            }
            guard !(await setup.isRunning(id)) else { throw DomainError(VPErrorCode.setupAlreadyRunning) }
            if driver.descriptor.exclusiveProviderAPI != nil, request.action == .link {
                try await requireUnboundInstance(id)
                guard record.canBindExclusiveProvider else { throw DomainError(VPErrorCode.providerUnsupported) }
                // A terminal login may have completed since the UI last refreshed.
                let fresh = await Self.isolatedProbe(driver, record, library, observer: observer)
                guard fresh.state == .notLoggedIn, fresh.capabilities.supportsCustomModelProviders == true else {
                    try await processor.submit(.updateInstances([Self.applying(fresh, to: record)]))
                    throw DomainError(VPErrorCode.providerUnsupported)
                }
            }
            if request.action == .unlink {
                if driver.descriptor.exclusiveProviderAPI != nil { record.state = .checking }
                record.models.removeAll { $0.providerID == request.id }
                record.capabilities.modelProviders.removeAll { $0.id == request.id }
            } else if request.action != .promote {
                let env = try await library.variables(record, preview: change)
                record = try await verifyProviderCandidate(request.id, record: record, driver: driver, env: env)
            }
            updated.append(record)
        }
        // Validate once per connection, including new, unlinked presets. Model-only
        // edits, removal and background refreshes never generate a paid request.
        if let entry = change.entry,
           [.create, .edit, .promote].contains(request.action) ||
            (request.action == .link && entry.provider.config.api == VPCustomModelProvider.messagesAPI) {
            try await entry.provider.verifyConnection(key: change.secret, fetch: providerVerificationFetch)
        }
        let current = await instanceMap()
        guard updated.allSatisfy({ current[$0.id] != nil }) else { throw DomainError(VPErrorCode.providerNotFound) }
        if request.action == .link, let id = reserved.first, current[id]?.canBindExclusiveProvider != true {
            throw DomainError(VPErrorCode.providerUnsupported)
        }
        let revision = try await library.commitSharedChange(change, request: request, command: command)
        if !updated.isEmpty {
            try await processor.submit(.environmentRevisions(Dictionary(uniqueKeysWithValues: updated.map { ($0.id, revision) })))
            for record in updated { await drivers[record.driver]?.closeInstance(record.id) }
            try await processor.submit(.updateInstances(updated))
            if request.action == .unlink { try await probe(only: updated[0].id) }
        }
        let records = Array(await instanceMap().values)
        return withBuiltinMCP(await library.list(records), records: records)
    }
}

extension AgentLibrary {
    func injectExclusiveProvider(_ binding: SharedProvider, api: String, for record: InstanceRecord,
                                 preview: SharedChange?, into env: inout [String: String]) throws {
        let linked = linkedProviders(record.id)
        guard record.nativeLoginObserved == false, record.authMode == .vendorCLI,
              state.cloudConfigs?[record.id.rawValue] == nil, linked.count <= 1,
              linked.first.map({ $0.provider.id == binding.provider.id }) ?? record.canBindExclusiveProvider,
              binding.provider.config.api == api,
              !binding.provider.config.skipCertificateVerification else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        if let host = URL(string: binding.provider.config.baseURL)?.host,
           PiCustomProvider.loopback(host) {
            env = SessionManager.bypassingProxyForLoopback(env)
        }
        if binding.provider.usesKey {
            env[binding.provider.variable] = try preview?.secret ?? sharedKey(binding)
        }
        try PiCustomProvider.inject([binding.provider], into: &env, driver: record.driver)
    }

    struct SharedProvider: Codable, Sendable {
        var provider: PiCustomProvider
        var instances: Set<String> = []
        var keyName: String?

        func savedKey(in vault: any SecretVault) throws -> String? {
            guard let keyName else { return nil }
            return try vault.get(keyName)
        }

        func summary(keyNames: Set<String>?) -> VPSharedModelProvider {
            .with {
                $0.option = VPMap.modelProvider(provider.option, modelIDs: provider.modelIDs)
                $0.modelIds = provider.modelIDs
                $0.instanceIds = instances.sorted()
                if provider.usesKey, let keyNames {
                    $0.apiKeyMissing = keyName.map(keyNames.contains) != true
                }
            }
        }
    }

    struct SharedChange: Sendable {
        var entry: SharedProvider?
        var affected: Set<String>
        var secret: String = ""
        var promotedKey: String?
    }
}
