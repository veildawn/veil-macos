import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

/// A separate capability, never inferred from support for a normal turn.
public protocol ToolFreeGeneration: ProviderDriver {
    func generateText(_ input: String, request: SessionRequest) async throws -> String
}

extension ClaudeDriver: ToolFreeGeneration {
    static func utilityArguments(_ selection: ModelSelection) -> [String] {
        var args = ["-p", "--tools", "", "--strict-mcp-config", "--disable-slash-commands",
                    "--no-session-persistence", "--output-format", "text", "--max-turns", "1",
                    "--settings", #"{"disableAllHooks":true}"#]
        if let model = selection.model { args += ["--model", model] }
        if let effort = selection.options["effort"], !effort.isEmpty { args += ["--effort", effort] }
        return args
    }

    public func generateText(_ input: String, request: SessionRequest) async throws -> String {
        guard let path = locateExecutable(override: request.executablePath, environment: request.environment),
              request.mcp == nil, request.externalMCP.isEmpty, input.utf8.count <= 8192 else {
            throw ProviderFailure(VPErrorCode.providerUnsupported)
        }
        let launch = try ClaudeProxy.prepareLaunch(environment: request.environment)
        var arguments = Self.utilityArguments(request.selection)
        if launch.spec != nil {
            if let idx = arguments.firstIndex(of: "--settings"), idx + 1 < arguments.count {
                arguments.removeSubrange(idx...(idx + 1))
            }
            arguments.append("--bare")
            arguments += launch.settingsArguments
        }
        // Pass text on stdin, never in the OS-visible argv or a prompt file.
        let output = try await CommandRunner.run(path, arguments, environment: launch.environment,
            directory: request.workspacePath, timeout: .seconds(30), maxOutputBytes: 8192, standardInput: Data(input.utf8),
            onStart: { request.processObserver?.started($0, kind: kind, owner: request.sessionID.rawValue) },
            onExit: { request.processObserver?.exited($0) })
        guard output.succeeded else { throw ProviderFailure(VPErrorCode.providerProcessExited) }
        return output.trimmedStdout
    }
}
