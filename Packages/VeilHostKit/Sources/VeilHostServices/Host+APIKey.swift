import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem

extension HostContext {
    // MARK: Provider API Key Authentication (ONB-04, PRV-10)

    func putProviderAPIKey(_ request: VPProviderAPIKeyPutRequest, commandID: String, origin: Origin) async throws -> VPProviderUpdateResponse {
        let trimmed = request.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (request.hasCustom || !trimmed.isEmpty), !trimmed.contains("\0"), !trimmed.contains("\r"), !trimmed.contains("\n") else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "api_key"])
        }
        let (id, record, driver, support) = try await resolveAPIKeyTarget(
            instanceID: request.instanceID,
            origin: origin,
            operation: .providerAPIKeyPut
        )

        let modelProvider = request.modelProvider.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.hasCustom {
            guard driver.descriptor.supportsCustomModelProviders, case .modelProviders = support else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "custom"])
            }
            return try await saveCustomProvider(request, record: record, driver: driver, target: modelProvider, key: trimmed)
        }
        switch support {
        case .environmentVariable(let envVar):
            guard modelProvider.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            var candidateEnv = try await library.variables(record)
            candidateEnv[envVar] = trimmed
            try await driver.prepareAPIKey(trimmed, context: ProbeContext(
                instanceID: id, environment: candidateEnv,
                executablePath: driver.descriptor.locateExecutable(override: record.executablePath, environment: candidateEnv),
                processObserver: observer))
            try await library.setAPIKey(trimmed, for: id)
            _ = try await submit(.setInstanceAuthMode(id: id, authMode: .apiKey), commandID: commandID, origin: origin)
        case let .vendorCLILogin(_, loginArguments, _):
            guard modelProvider.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            let env = try await library.variables(record)
            guard let executable = driver.descriptor.locateExecutable(override: record.executablePath, environment: env) else {
                throw DomainError(VPErrorCode.providerNotInstalled, ["driver": record.driver],
                                  recovery: [.runSetup(instance: id, driver: record.driver)])
            }
            try await runVendorStdinLogin(executable: executable, arguments: loginArguments,
                                          environment: env, secret: trimmed, driver: record.driver)
            _ = try await submit(.setInstanceAuthMode(id: id, authMode: .apiKey), commandID: commandID, origin: origin)
        case let .modelProviders(environmentVariables, _):
            guard !modelProvider.isEmpty, let envVar = environmentVariables[modelProvider] else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            // A failed probe must leave the active credential and session untouched.
            let revision = await library.revision(id)
            var env = try await library.variables(record)
            env[envVar] = trimmed
            let verified = try await verifyProviderCandidate(modelProvider, record: record, driver: driver, env: env)
            try await ModelProviderBinding.verifyBuiltInKey(trimmed, provider: modelProvider, driver: record.driver,
                                                        models: verified.models, fetch: providerVerificationFetch)
            guard await processor.read({ $0.instances[id] != nil }) else { throw DomainError(VPErrorCode.providerNotFound) }
            let updated = try await library.saveCustomProviders(nil, for: id, expectedRevision: revision, variable: envVar, key: trimmed)
            return try await publishVerifiedProvider(verified, driver: driver, revision: updated)
        }

        return try await finalizeAPIKeyChange(id: id, driver: driver, support: support)
    }

    func deleteProviderAPIKey(_ request: VPProviderAPIKeyDeleteRequest, commandID: String, origin: Origin) async throws -> VPProviderUpdateResponse {
        let (id, record, driver, support) = try await resolveAPIKeyTarget(
            instanceID: request.instanceID,
            origin: origin,
            operation: .providerAPIKeyDelete
        )

        let modelProvider = request.modelProvider.trimmingCharacters(in: .whitespacesAndNewlines)
        switch support {
        case .environmentVariable:
            guard modelProvider.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            try await library.removeAPIKey(for: record, driver: driver)
            _ = try await submit(.setInstanceAuthMode(id: id, authMode: .vendorCLI), commandID: commandID, origin: origin)
        case let .vendorCLILogin(_, _, logoutArguments):
            guard modelProvider.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            let env = try await library.variables(record)
            if let executable = driver.descriptor.locateExecutable(override: record.executablePath, environment: env) {
                _ = try? await CommandRunner.run(executable, logoutArguments, environment: env,
                                                 directory: env["HOME"], timeout: .seconds(15))
            }
            _ = try await submit(.setInstanceAuthMode(id: id, authMode: .vendorCLI), commandID: commandID, origin: origin)
        case let .modelProviders(environmentVariables, logoutArguments):
            if driver.descriptor.supportsCustomModelProviders,
               record.capabilities.modelProviders.contains(where: { $0.id == modelProvider && $0.custom != nil }) {
                let revision = await library.revision(id)
                var providers = await library.customProviders(for: id)
                guard let index = providers.firstIndex(where: { $0.id == modelProvider }) else {
                    throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
                }
                let removed = providers.remove(at: index)
                let updated = try await library.saveCustomProviders(providers, for: id, expectedRevision: revision,
                                                               variable: removed.variable, key: nil)
                try await processor.submit(.environmentRevisions([id: updated]))
                await driver.closeInstance(id)
                var next = record
                next.models.removeAll { $0.providerID == modelProvider }
                next.capabilities.modelProviders.removeAll { $0.id == modelProvider }
                try await processor.submit(.updateInstances([next]))
                try await probe(only: id)
                guard let current = await processor.read({ $0.instances[id] }) else { throw DomainError(VPErrorCode.providerNotFound) }
                return VPProviderUpdateResponse.with { $0.provider = VPMap.instance(current) }
            }
            let validIDs = Set(record.capabilities.modelProviders.map(\.id))
            guard !modelProvider.isEmpty, validIDs.contains(modelProvider) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            let initialEnv = try await library.variables(record)
            guard let executable = driver.descriptor.locateExecutable(override: record.executablePath, environment: initialEnv) else {
                throw DomainError(VPErrorCode.providerNotInstalled, ["driver": record.driver],
                                  recovery: [.runSetup(instance: id, driver: record.driver)])
            }
            var env = initialEnv
            if let envVar = environmentVariables[modelProvider] { env.removeValue(forKey: envVar) }
            let context = ProbeContext(instanceID: id, environment: env, executablePath: executable)
            if !logoutArguments.isEmpty,
               let arguments = try await driver.modelProviderLogoutArguments(logoutArguments, provider: modelProvider,
                                                                             context: context) {
                let result = try? await CommandRunner.run(executable, arguments,
                                                         environment: env, directory: env["HOME"], timeout: .seconds(15))
                guard result?.succeeded == true else {
                    throw DomainError(VPErrorCode.providerProcessExited, ["driver": record.driver, "reason": "logout"])
                }
            }
            if let envVar = environmentVariables[modelProvider] {
                try await library.removeAPIKey(for: id, environmentVariable: envVar)
            }
        }

        return try await finalizeAPIKeyChange(id: id, driver: driver, support: support)
    }

    /// Manual IDs and public templates need no vault access. For an endpoint
    /// lookup, read the saved address and key together.
    func previewCatalog(_ request: VPProviderCatalogPreviewRequest) async throws -> VPProviderCatalogPreviewResponse {
        let ids: [String]
        var apis: [String: VPModelAPIs] = [:]
        if !request.manualIds.isEmpty {
            ids = try ModelProviderBinding.validatedModelIDs(request.manualIds)
        } else if let templates = request.catalogTemplates {
            let catalog = try await ProviderTemplateCatalog.load(templates: templates, fetch: providerVerificationFetch)
            ids = catalog.modelIDs
            apis = catalog.modelAPIs.mapValues { values in .with { $0.apis = values } }
        } else {
            let key = request.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let previous: ModelProviderBinding?
            let savedKey: String?
            let driver: String?
            if request.instanceID.isEmpty {
                (previous, savedKey) = try await library.sharedPreview(request.id, needsKey: request.editing && key.isEmpty)
                driver = nil
            } else {
                let (_, record, _, _) = try await resolveAPIKeyTarget(instanceID: request.instanceID,
                    origin: .local, operation: .providerCatalogPreview)
                let (_, current, environment) = try await library.customProviderPreview(record, editing: request.id)
                previous = current.first { $0.id == request.id }
                savedKey = previous.flatMap { environment[$0.variable] }
                driver = record.driver
            }
            guard request.editing == (previous != nil) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            let input = VPCustomModelProvider.with {
                $0.baseURL = request.baseURL
                $0.apiBaseUrls = request.apiBaseUrls
                $0.skipCertificateVerification = request.skipCertificateVerification
                $0.api = request.api
                $0.anthropicBearer = request.anthropicBearer
            }
            let (provider, _) = try await Self.prepareCustomProvider(request.id, input: input, key: key,
                previous: previous, savedKey: savedKey, modelsOnly: false, driver: driver)
            ids = provider.modelIDs
            apis = VPMap.modelAPIs(provider.config)
        }
        return .with {
            $0.modelIds = ids
            $0.modelApis = apis
            $0.presets = VPMap.modelPresets(ids)
        }
    }

    /// Verify a candidate overlay
    /// through the selected driver's probe and catalog before changing the saved setup.
    private func saveCustomProvider(_ request: VPProviderAPIKeyPutRequest, record: InstanceRecord, driver: any ProviderDriver,
                                target: String, key: String) async throws -> VPProviderUpdateResponse {
        let id = record.id
        guard request.custom.api != VPCustomModelProvider.messagesAPI else { throw DomainError(VPErrorCode.providerUnsupported) }
        let (revision, current, environment) = try await library.customProviderPreview(record, editing: target)
        var providers = current
        let previous = providers.first { $0.id == target }
        guard request.editingCustom == (previous != nil), !request.modelSettingsOnly || previous != nil else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
        }
        var env = environment
        let (prepared, secret) = try await Self.prepareCustomProvider(target, input: request.custom, key: key,
            previous: previous, savedKey: previous.flatMap { env[$0.variable] }, modelsOnly: request.modelSettingsOnly,
            driver: record.driver)
        var custom = prepared
        if !request.modelSettingsOnly {
            if request.custom.verifiesMultipleAPIs {
                custom = try await prepared.detectingAPIs(key: secret, shared: false, driver: record.driver, fetch: providerVerificationFetch)
            } else {
                try await custom.verifyConnection(key: secret, driver: record.driver, fetch: providerVerificationFetch)
            }
        }
        if let index = providers.firstIndex(where: { $0.id == target }) { providers[index] = custom }
        else { providers.append(custom) }
        try ModelProviderBinding.inject(providers, into: &env, driver: record.driver)
        if custom.usesKey { env[custom.variable] = secret }
        let verified = try await verifyProviderCandidate(target, record: record, driver: driver, env: env)
        guard await processor.read({ $0.instances[id] != nil }) else { throw DomainError(VPErrorCode.providerNotFound) }
        let updated = try await library.saveCustomProviders(providers, for: id, expectedRevision: revision,
                                                       variable: custom.variable, key: custom.usesKey ? secret : nil)
        return try await publishVerifiedProvider(verified, driver: driver, revision: updated)
    }

    private func publishVerifiedProvider(_ verified: InstanceRecord, driver: any ProviderDriver,
                                         revision: UInt64) async throws -> VPProviderUpdateResponse {
        try await processor.submit(.environmentRevisions([verified.id: revision]))
        await driver.closeInstance(verified.id)
        try await processor.submit(.updateInstances([verified]))
        return VPProviderUpdateResponse.with { $0.provider = VPMap.instance(verified) }
    }

    static func prepareCustomProvider(_ target: String, input: VPCustomModelProvider, key: String,
                                      previous: ModelProviderBinding?, savedKey: String?, modelsOnly: Bool,
                                      driver: String?) async throws -> (ModelProviderBinding, String) {
        let shared = driver == nil
        let models = input.models.map { model in
            CustomModelSettings(id: model.id, efforts: model.efforts, effortValues: model.effortValues,
                                effortNames: model.effortNames, imageInput: model.imageInput,
                                contextWindow: model.contextWindow == 0 ? nil : Int(clamping: model.contextWindow),
                                maxOutputTokens: model.maxOutputTokens == 0 ? nil : Int(clamping: model.maxOutputTokens))
        }
        var secret = key
        let custom: ModelProviderBinding
        if modelsOnly {
            guard let previous else { throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"]) }
            // Capabilities are local declarations; keep the saved catalog and key.
            let modelID = input.modelSettingsTarget
            if modelID.isEmpty {
                custom = try previous.declaring(models)
            } else {
                guard previous.modelIDs.contains(modelID), models.count <= 1,
                      models.allSatisfy({ $0.id == modelID }) else {
                    throw DomainError(VPErrorCode.invalidArgument, ["field": "model_settings"])
                }
                let others = previous.config.models.filter { $0.id != modelID }
                custom = try previous.declaring(others + models)
            }
            secret = savedKey ?? ""
            guard !previous.usesKey || !secret.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "api_key"]) }
        } else {
            // Preserve independent parameter edits made since the sheet opened.
            var overrides = previous?.config.models ?? models
            if !input.editedModelIds.isEmpty {
                let edited = Set(input.editedModelIds)
                guard input.manualOnly, edited.isSubset(of: input.manualModelIds),
                      models.allSatisfy({ edited.contains($0.id) }) else {
                    throw DomainError(VPErrorCode.invalidArgument, ["field": "model_settings"])
                }
                overrides = (previous?.config.models ?? []).filter { !edited.contains($0.id) } + models
            }
            let automatic = input.verifiesMultipleAPIs
            let preferred = previous?.config.api == VPCustomModelProvider.responsesAPI
                ? VPCustomModelProvider.responsesAPI : VPCustomModelProvider.completionsAPI
            var candidate = CustomModelProvider(
                baseURL: input.baseURL, api: automatic ? preferred : input.api, manualModelIDs: input.manualModelIds, models: overrides,
                skipCertificateVerification: input.skipCertificateVerification, displayName: input.displayName, anthropicBearer: input.anthropicBearer)
            candidate.modelAPIs = input.modelApis.mapValues(\.apis)
            candidate.modelAPIOverrides = input.modelApiOverrides
            if !input.apiBaseUrls.isEmpty {
                candidate = try ModelProviderBinding.explicitConfiguration(candidate, addresses: input.apiBaseUrls, shared: shared)
            } else if automatic {
                candidate.baseURL = try ModelProviderBinding.normalized(input.baseURL, automatic: true).absoluteString
            }
            let config = try ModelProviderBinding.validated(id: target, config: candidate)
            if secret.isEmpty, let previous, previous.usesKey {
                let unchanged = config.explicitEndpoints
                    ? previous.config.apiBaseURLs == config.apiBaseURLs
                    : !previous.config.explicitEndpoints && previous.config.connectionBaseURL == config.baseURL
                guard unchanged, let saved = savedKey, !saved.isEmpty else {
                    throw DomainError(VPErrorCode.invalidArgument, ["field": "api_key"])
                }
                secret = saved
            }
            if secret.isEmpty, config.explicitEndpoints,
               config.routes.contains(where: { !ModelProviderBinding.loopback(URL(string: $0.baseURL)?.host ?? "") }) {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "api_key"])
            }
            if automatic && !input.manualOnly {
                custom = try await ModelProviderBinding.discoverCatalog(id: target, config: config, key: secret, driver: driver,
                                                                   shared: shared, preferBearer: input.anthropicBearer)
            } else {
                custom = try await ModelProviderBinding.prepare(id: target, config: config, key: secret,
                                                          manualOnly: input.manualOnly, driver: driver)
            }
        }
        return (custom, secret)
    }

    func verifyProviderCandidate(_ target: String, record: InstanceRecord, driver: any ProviderDriver,
                                 env: [String: String]) async throws -> InstanceRecord {
        let id = record.id
        let result = await driver.probe(ProbeContext(instanceID: id, environment: env, processObserver: observer))
        if let error = result.error, !result.state.isRunnable { throw error }
        let candidate = Self.applying(result, to: record, entry: manifest.first { $0.driver == record.driver },
                                      latest: releases.latest(record.driver, path: result.executablePath))
        guard let verified = await Self.verifyProvider(target, previous: record, candidate: candidate, probe: result,
                                                       harvester: harvester, previewEnvironment: env) else {
            throw DomainError(VPErrorCode.providerModelUnavailable, ["driver": record.driver])
        }
        return verified
    }

    private func resolveAPIKeyTarget(
        instanceID rawID: String,
        origin: Origin,
        operation: VPOperation
    ) async throws -> (InstanceID, InstanceRecord, any ProviderDriver, APIKeySupport) {
        let id: InstanceID = try Self.id(rawID, "instance_id")
        guard let record = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        guard let driver = drivers[record.driver], !driver.descriptor.isPlaceholder, !driver.descriptor.isSynthetic,
              let support = driver.descriptor.apiKeySupport else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        guard !(await setup.isRunning(id)) else {
            throw DomainError(VPErrorCode.setupAlreadyRunning, ["instance": id.rawValue])
        }
        return (id, record, driver, support)
    }

    private func finalizeAPIKeyChange(
        id: InstanceID,
        driver: any ProviderDriver,
        support: APIKeySupport
    ) async throws -> VPProviderUpdateResponse {
        let revision = try await library.invalidate(id)
        try await processor.submit(.environmentRevisions([id: revision]))
        await driver.closeInstance(id)
        try? await probe(only: id)
        if case .modelProviders = support {
            try? await harvester.refresh(id)
        }
        guard let updated = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        return VPProviderUpdateResponse.with { $0.provider = VPMap.instance(updated) }
    }

    /// Passes an API key into the vendor's official CLI login command via stdin
    /// inside the isolated instance environment; never logs the secret or output.
    private func runVendorStdinLogin(executable: String, arguments: [String], environment: [String: String],
                                     secret: String, driver: String) async throws {
        let process: ChildProcess
        do {
            process = try ChildProcess(executable: executable, arguments: arguments,
                                       environment: environment, directory: environment["HOME"], pipeStdin: true)
        } catch {
            throw DomainError(VPErrorCode.providerProcessExited, ["driver": driver, "reason": "spawn"])
        }
        let stdoutTask = Task { for await _ in process.stdout {} }
        let stderrTask = Task { for await _ in process.stderr {} }
        defer {
            stdoutTask.cancel()
            stderrTask.cancel()
        }

        guard process.write(Data((secret + "\n").utf8)) else {
            await process.terminate(grace: .milliseconds(500))
            throw DomainError(VPErrorCode.providerProcessExited, ["driver": driver, "reason": "login"])
        }
        process.closeStdin()

        guard let code = await process.wait(timeout: .seconds(20)) else {
            await process.terminate(grace: .milliseconds(500))
            throw DomainError(VPErrorCode.providerProcessExited, ["driver": driver, "reason": "timeout"])
        }
        guard code == 0 else {
            throw DomainError(VPErrorCode.providerProcessExited, ["driver": driver, "reason": "exit \(code)"])
        }
    }
}

extension AgentLibrary {
    /// A failed native cleanup must leave the Keychain entry available for retry.
    func removeAPIKey(for record: InstanceRecord, driver: any ProviderDriver) throws {
        if let cleanup = driver.removeStoredAPIKey {
            let env = try environment.make(record, isolation: driver.descriptor.isolation)
            do {
                try cleanup(ProbeContext(instanceID: record.id, environment: env))
            } catch let failure as ProviderFailure {
                throw failure.error
            } catch {
                throw DomainError(VPErrorCode.isolationFailed)
            }
        }
        try removeAPIKey(for: record.id)
    }
}
