import VeilEngine
import VeilProtocol

extension DriverDescriptor {
    /// Use the very same mode table for the picker and for execution. A
    /// fallback describes an unsupported mode and must never enable that mode.
    func capabilities(nativeModes: [RuntimeMode: String] = [:], clientModes: Set<RuntimeMode> = [],
                      fallbacks: [RuntimeMode: RuntimeMode] = [:], resume: Bool, steer: Bool,
                      imageInput: Bool, usageReporting: Bool, compaction: Bool, accountUsage: Bool,
                      nativeSubagents: Bool, modelSwitchInSession: Bool, systemInstructions: Bool = false,
                      rollback: Bool = false) -> Capabilities {
        var result = Capabilities(permissionModes: Set(nativeModes.keys).union(clientModes))
        if result.permissionModes.contains(.supervised) {
            switch readOnlyRoles {
            case .native: result.supervisedReadOnly = true
            case .sandbox: result.supervisedReadOnly = SessionFileAccess.available
            case .unsupported: break
            }
        }
        result.modeSupport = fallbacks.mapValues { RuntimeModeSupport(fallback: $0) }
        for mode in result.permissionModes {
            result.modeSupport[mode] = RuntimeModeSupport(nativeID: nativeModes[mode])
        }
        if receivesBuiltinMCP {
            result.mcp = isolation?.http == true ? .http : .stdio
        }
        if case .modelProviders = apiKeySupport {
            result.loginTargetKind = .modelProvider
            result.supportsCustomModelProviders = supportsCustomModelProviders
        } else {
            result.apiKeyEnvVar = apiKeySupport?.environmentVariableLabel
        }
        result.cloudProviders = cloudProviderSupport?.providers
        result.exclusiveProviderAPI = exclusiveProviderAPI
        result.resume = resume
        result.steer = steer
        result.imageInput = imageInput
        result.usageReporting = usageReporting
        result.compaction = compaction
        result.accountUsage = accountUsage
        result.nativeSubagents = nativeSubagents
        result.modelSwitchInSession = modelSwitchInSession
        result.systemInstructions = systemInstructions
        result.rollback = rollback
        return result
    }
}

/// Interpretation of persisted records, including when no process is live.
/// Keep the vendor's boundary decoder and quota semantics next to the driver.
struct DriverPolicy: Sendable, Equatable {
    struct Boundary: Sendable, Equatable {
        let prefix: String
        var numeric = false

        func encode(_ value: String) -> String { prefix + value }

        func decode(_ boundary: String?) -> String? {
            guard let boundary, boundary.hasPrefix(prefix) else { return nil }
            let value = String(boundary.dropFirst(prefix.count))
            guard !value.isEmpty, !numeric || Int64(value) != nil else { return nil }
            return value
        }
    }

    enum Rollback: Sendable, Equatable {
        case unrestricted, disabled, nativeID, tagged(Boundary)

        func accepts(_ id: String?) -> Bool {
            switch self {
            case .unrestricted: true
            case .disabled: false
            case .nativeID: id?.isEmpty == false
            case .tagged(let boundary): boundary.decode(id) != nil
            }
        }
    }

    struct Quota: Sendable, Equatable {
        enum Scope { case model, all, excludingMCP }
        var scope = Scope.model
        var includeBonus = false
        var allowSingleSpendingWindow = false
        var providerID: String?
        var accountKind: String?

        func applies(to model: ModelInfo?) -> Bool {
            providerID == nil || providerID == model?.providerID
        }
    }

    var steeringMedia: VPSteeringMedia = .image
    var rollback = Rollback.unrestricted
    var quota = Quota()
    var verificationPlans: [String: String] = [:]
    var interactivePlan: InteractivePlan?
    var loginAccountKinds: [String: Set<String>] = [:]

    struct InteractivePlan: Sendable, Equatable {
        let prefix: String
        let suffix: String
        func providerID(for target: String) -> String { prefix + target + suffix }
    }
}

extension InstanceRecord {
    public func hasAccountPlan(_ target: String) -> Bool {
        let policy = DriverRegistry.builtInDescriptors[driver]?.policy
        if let kinds = policy?.loginAccountKinds[target] {
            return account.map { kinds.contains($0.kind) } ?? false
        }
        if let plan = policy?.interactivePlan {
            let id = plan.providerID(for: target)
            return models.contains { $0.supportsInteractiveApproval && $0.providerID == id }
        }
        return models.contains { $0.promptLoginTarget == target }
    }
}

extension DriverDescriptor {
    func withPolicy(_ policy: DriverPolicy) -> Self {
        var result = self
        result.policy = policy
        return result
    }
}
