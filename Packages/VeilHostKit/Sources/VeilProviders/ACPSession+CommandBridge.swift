import Foundation
import VeilEngine
import VeilProtocol

extension ACPSession {
    /// DSH's ACP server forwards slash lines as plain prompt text. Native commands
    /// (excluding local/Veil skills, which DSH resolves on `session/prompt`) run
    /// through the Cordis plugin's `commands` registry instead.
    func bridgeCommandLine(in input: [TurnInput]) -> String? {
        guard !input.contains(where: { $0.handoffFrom != nil }),
              let first = input.first, input.dropFirst().isEmpty, first.skillInput == nil,
              let token = SlashCommandInfo.name(in: first.text), token.lowercased() != "compact" else { return nil }
        return first.text
    }

    func runBridgeCommand(line: String, input: [TurnInput], instructions: String?, native: String,
                       onQueued: @escaping @Sendable () -> Void) async throws -> TurnOutcome {
        let supportsImages = capabilities.imageInput && (features.imageAdvertised ?? true)
        let images = try ProviderMapping.prompt(input, imageLimit: supportsImages ? 6 * 1024 * 1024 : 0).images
        let result: JSONValue
        do {
            result = try await bridgeReplies.send(timeout: .seconds(86_400), timedOutError: {
                JSONRPCConnection.Failure.timedOut("_veil/command")
            }) { [self] seq in
                var params: [String: JSONValue] = [
                    "sessionId": sessionID, "seq": .int(seq), "line": .string(line), "images": .array(images),
                ]
                if let instructions, !instructions.isEmpty { params["instructions"] = .string(instructions) }
                rpc.notify("_veil/command", .object(params))
                onQueued()
                return true
            }
        } catch JSONRPCConnection.Failure.timedOut {
            rpc.notify("session/cancel", ["sessionId": sessionID])
            return .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": profile.kind,
                                                                       "message": "Slash command timed out"]))
        }
        if result["cancelled"] == true { return .interrupted }
        guard result["handled"] == true else {
            let params: JSONValue = ["sessionId": sessionID,
                                     "prompt": ACPMapping.prompt(input, images: supportsImages, instructions: instructions)]
            return promptOutcome(try await requestPrompt(params, turn: native, onQueued: onQueued), turn: native)
        }
        if let message = result["error"]?.string, !message.isEmpty {
            return .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": profile.kind, "message": message]))
        }
        return .completed
    }

    /// Returns true when the notification was consumed by the DSH bridge.
    func handleBridgeNotification(_ method: String, _ params: JSONValue) -> Bool {
        if method == "_veil/steerResult" || method == "_veil/compactResult" || method == "_veil/commandResult",
           let seq = params["seq"]?.int {
            bridgeReplies.resolve(seq, returning: params)
            return true
        }
        if method == "_veil/commandOutput" {
            guard let seq = params["seq"]?.int, let text = params["text"]?.string, !text.isEmpty else { return true }
            let (sid, turn) = state.withLock { ($0.sessionID, $0.turn) }
            if params["sessionId"]?.string == sid {
                emit(.itemCompleted(AgentItem(nativeID: "command-result-\(seq)", kind: .assistantMessage,
                                              status: .completed, text: text)), turn: turn)
            }
            return true
        }
        if method == "_veil/commands", let sid = params["sessionId"]?.string {
            let commands = ACPMapping.slashCommands(params["commands"])
            let publish = state.withLock { state -> Bool in
                guard !state.sessionID.isEmpty, state.sessionID == sid else { return false }
                state.advertisedCommands = commands
                return !commands.isEmpty
            }
            if publish { continuation.yield(SessionEvent(.slashCommandsPublished(commands))) }
            return true
        }
        return false
    }
}
