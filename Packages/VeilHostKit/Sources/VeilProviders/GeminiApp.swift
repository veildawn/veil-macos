import ApplicationServices
import Foundation
import VeilEngine
import VeilProtocol

/// This agent uses the user's desktop login. No CLI, isolated account, API key or MCP bridge.
public struct GeminiAppDriver: ProviderDriver {
    public let kind = "gemini"
    public init() {}

    public var descriptor: DriverDescriptor {
        var value = DriverDescriptor(supportsPassiveLoginCheck: false)
        value.desktopApplication = true
        return value
    }

    static var capabilities: Capabilities {
        var value = Capabilities()
        value.desktopApplication = true
        value.modeSupport = [.supervised: RuntimeModeSupport(nativeName: "Gemini")]
        value.resume = true
        return value
    }

    static let bundleID = "com.google.GeminiMacOS"
    static let path = "/Applications/Gemini.app"

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        var result = ProbeResult(state: .notInstalled, capabilities: Self.capabilities)
        let path = context.executablePath ?? Self.path
        guard let app = Bundle(path: path), app.bundleIdentifier == Self.bundleID,
              let binary = app.executablePath, FileManager.default.isExecutableFile(atPath: binary) else { return result }
        result.executablePath = path
        result.version = app.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard AXIsProcessTrusted() else {
            result.state = .error
            result.error = DomainError(VPErrorCode.desktopAccessibility)
            return result
        }
        result.state = .ready
        result.models = GeminiModel.allCases.map(\.model)
        return result
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        guard AXIsProcessTrusted() else { throw ProviderFailure(VPErrorCode.desktopAccessibility) }
        return try GeminiSession(request: request, desktop: GeminiDesktop.shared)
    }
}

/// The two entries in the Tasks model picker. Chat has a different model list.
enum GeminiModel: String, CaseIterable, Sendable {
    case helium = "gemini-helium"
    case neon = "gemini-neon"

    var model: ModelInfo {
        var result = ModelInfo(id: rawValue, displayName: self == .helium ? "Helium" : "Neon", isDefault: self == .helium)
        result.supportsExternalMCP = false
        result.supportsInteractiveApproval = false
        return result
    }

    static func resolve(_ id: String?) throws -> Self {
        // Allow retrying a Tasks turn created before the native picker was added.
        guard let id, id != "gemini-tasks" else { return .helium }
        guard let model = Self(rawValue: id) else { throw ProviderFailure(VPErrorCode.providerModelUnavailable) }
        return model
    }

    /// Selector labels contain a localized action, option labels a localized subtitle.
    func matches(_ label: String) -> Bool {
        let names = self == .helium ? ["helium", "氦"] : ["neon", "氖"]
        return label.lowercased().components(separatedBy: CharacterSet(charactersIn: ",，、\n"))
            .contains { names.contains($0.trimmingCharacters(in: .whitespaces)) }
    }
}

struct GeminiTarget: Sendable {
    let defaultModel: GeminiModel
    let folder: URL?
    let conversation: String?

    init(request: SessionRequest) throws {
        defaultModel = try GeminiModel.resolve(request.defaultModelID)
        _ = try GeminiModel.resolve(request.selection.model)
        if request.isScratchWorkspace {
            folder = nil
        } else {
            guard request.workspacePath.hasPrefix("/") else { throw ProviderFailure(VPErrorCode.desktopFolder) }
            folder = URL(fileURLWithPath: request.workspacePath).resolvingSymlinksInPath().standardizedFileURL
        }
        conversation = request.resumeNativeSessionID
        if let conversation, !conversation.hasPrefix("sidebar.conversation.") {
            throw ProviderFailure(VPErrorCode.desktopConversation)
        }
    }
}

struct GeminiTurn: Sendable {
    let conversation: String
    let prompt: String
    let folder: URL?
}

struct GeminiFrame: Sendable {
    let busy: Bool
    var text = ""
    var progress = ""
}

protocol GeminiTransport: Sendable {
    func send(_ prompt: String, model: GeminiModel, folder: URL?, conversation: String?) async throws -> GeminiTurn
    /// nil means the app is locked, in use, or displaying another running conversation.
    func read(_ turn: GeminiTurn) async throws -> GeminiFrame?
    func stop(_ turn: GeminiTurn) async throws
}

/// The UI can replace entire blocks while formatting Markdown. Only append proven suffixes.
struct GeminiStream {
    var text = ""
    var progress = ""
    private var idleSince: ContinuousClock.Instant?

    mutating func suspend() { idleSince = nil }

    mutating func update(_ frame: GeminiFrame, at now: ContinuousClock.Instant = .now) -> [AgentEvent] {
        var events: [AgentEvent] = []
        if !frame.progress.isEmpty, frame.progress != progress {
            progress = frame.progress
            events.append(.itemUpdated(AgentItem(nativeID: "progress", kind: .reasoning, text: progress)))
        }
        // A transient placeholder must never finalize the previous partial reply.
        if frame.busy || frame.text != text { idleSince = nil }
        if frame.text.isEmpty && !text.isEmpty { return events }
        if !frame.text.isEmpty, frame.text != text {
            if frame.text.hasPrefix(text) {
                events.append(.textDelta(nativeItemID: "reply", kind: .assistantMessage, text: String(frame.text.dropFirst(text.count))))
            } else {
                events.append(.itemUpdated(AgentItem(nativeID: "reply", kind: .assistantMessage, text: frame.text)))
            }
            text = frame.text
        }
        guard !frame.busy else { return events }
        if idleSince == nil { idleSince = now }
        guard let idleSince, now - idleSince >= .milliseconds(650) else { return events }
        if !progress.isEmpty {
            events.append(.itemCompleted(AgentItem(nativeID: "progress", kind: .reasoning, status: .completed, text: progress)))
        }
        if text.isEmpty {
            events.append(.turnCompleted(.failed(DomainError(VPErrorCode.desktopAttention))))
        } else {
            events.append(.itemCompleted(AgentItem(nativeID: "reply", kind: .assistantMessage, status: .completed, text: text)))
            events.append(.turnCompleted(.completed))
        }
        return events
    }
}

actor GeminiSession: ProviderSession {
    nonisolated let capabilities = GeminiAppDriver.capabilities
    nonisolated let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation
    private let desktop: any GeminiTransport
    private let target: GeminiTarget
    private let instructions: String?
    private var conversation: String?
    private var active: GeminiTurn?
    private var turnID: String?
    private var task: Task<Void, Never>?
    private var starting = false
    private var closed = false
    private var stopping = false

    init(request: SessionRequest, desktop: any GeminiTransport) throws {
        target = try GeminiTarget(request: request)
        conversation = target.conversation
        instructions = request.systemInstructions
        self.desktop = desktop
        (events, continuation) = AsyncStream.makeStream()
    }

    func startTurn(_ turn: TurnStart) async throws {
        guard !closed, !starting, active == nil else { throw ProviderFailure(VPErrorCode.desktopConversation) }
        guard turn.runtimeMode == .supervised else {
            throw ProviderFailure(VPErrorCode.providerUnsupportedMode)
        }
        let model = try turn.selection.model.map { try GeminiModel.resolve($0) } ?? target.defaultModel
        guard turn.input.allSatisfy({ $0.attachments.isEmpty }) else {
            throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "attachment"])
        }
        var prompt = try ProviderMapping.textWithFiles(turn.input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "message"]) }
        if conversation == nil, let instructions, !instructions.isEmpty {
            prompt = ProviderMapping.annotatedInstructions(instructions) + "\n\n" + prompt
        }
        starting = true
        defer { starting = false }
        let sent = try await desktop.send(prompt, model: model, folder: target.folder, conversation: conversation)
        guard !closed else { throw ProviderFailure(VPErrorCode.providerSessionLost) }
        conversation = sent.conversation
        active = sent
        let id = turn.turnID.rawValue
        turnID = id
        continuation.yield(SessionEvent(.sessionReady(nativeSessionID: sent.conversation)))
        continuation.yield(SessionEvent(.turnStarted(nativeTurnID: id), nativeTurnID: id))
        task = Task { await self.observe(sent, id: id) }
    }

    private func observe(_ sent: GeminiTurn, id: String) async {
        var stream = GeminiStream()
        let deadline = ContinuousClock.now + .seconds(3600)
        do {
            while !Task.isCancelled {
                guard ContinuousClock.now < deadline else { throw ProviderFailure(VPErrorCode.desktopAttention) }
                let frame = try await desktop.read(sent)
                guard !Task.isCancelled, !stopping else { return }
                if let frame {
                    for event in stream.update(frame) {
                        continuation.yield(SessionEvent(event, nativeTurnID: id))
                        if case .turnCompleted = event { active = nil; task = nil; return }
                    }
                } else {
                    stream.suspend()
                }
                let delay = frame == nil ? 1200 : (frame?.text.isEmpty == true ? 350 : 100)
                try await Task.sleep(for: .milliseconds(delay))
            }
        } catch {
            guard !Task.isCancelled, !stopping else { return }
            let failure = (error as? ProviderFailure)?.error ?? DomainError(VPErrorCode.desktopConversation)
            continuation.yield(SessionEvent(.turnCompleted(.failed(failure)), nativeTurnID: id))
            active = nil
            task = nil
        }
    }

    func interrupt() async throws {
        guard let active, !stopping else { return }
        stopping = true
        task?.cancel()
        defer { task = nil; self.active = nil; stopping = false }
        do {
            try await desktop.stop(active)
            continuation.yield(SessionEvent(.turnCompleted(.interrupted), nativeTurnID: turnID))
        } catch {
            continuation.yield(SessionEvent(.turnCompleted(.failed(DomainError(VPErrorCode.desktopAttention))), nativeTurnID: turnID))
        }
    }

    func close() async {
        closed = true
        task?.cancel()
        task = nil
        active = nil
        continuation.finish()
    }

    func steer(_ input: TurnInput) async throws { throw ProviderFailure(VPErrorCode.turnSteerUnsupported) }
    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        throw DecisionSendError.notPending
    }
}
