import VeilEngine
import VeilProtocol
import VeilProviders

extension HostContext {
    func changeSharedProvider(_ request: VPSharedProviderChangeRequest, command: String) async throws -> VPAgentLibrary {
        guard let change = try await library.prepareSharedChange(request, command: command) else {
            let records = Array(await instanceMap().values)
            return withBuiltinMCP(await library.list(records), records: records)
        }

        // A catalog fetch happens once. Check every affected adapter against
        // that same snapshot before publishing a change to any of them.
        var updated: [InstanceRecord] = []
        for raw in change.affected.sorted() {
            let id: InstanceID = try Self.id(raw, "instance_id")
            guard var record = await processor.read({ $0.instances[id] }),
                  let driver = drivers[record.driver], driver.descriptor.supportsCustomModelProviders,
                  change.entry != nil else { throw DomainError(VPErrorCode.providerUnsupported) }
            guard !(await setup.isRunning(id)) else { throw DomainError(VPErrorCode.setupAlreadyRunning) }
            if request.action == .unlink {
                record.models.removeAll { $0.providerID == request.id }
                record.capabilities.modelProviders.removeAll { $0.id == request.id }
            } else if request.action != .promote {
                let env = try await library.variables(record, preview: change)
                record = try await verifyCustomProvider(request.id, record: record, driver: driver, env: env)
            }
            updated.append(record)
        }
        let current = await instanceMap()
        guard updated.allSatisfy({ current[$0.id] != nil }) else { throw DomainError(VPErrorCode.providerNotFound) }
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
