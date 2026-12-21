import Foundation
import VeilEngine
import VeilProtocol

/// Shared formatting and instruction helpers used across provider mappings.
enum ProviderMapping {
    /// A text-only transport must keep attachments (even without a caption).
    /// Encode names and paths as data, including quotes and newlines.
    static func textWithFiles(_ inputs: [TurnInput]) throws -> String {
        try prompt(inputs, imageLimit: 0).text
    }

    static func prompt(_ inputs: [TurnInput], imageLimit: Int = 6 * 1024 * 1024) throws -> (text: String, images: [JSONValue]) {
        var parts: [String] = []
        var images: [JSONValue] = []
        for input in inputs {
            if !input.text.isEmpty { parts.append(input.text) }
            for file in input.attachments {
                guard let path = file.path, !path.isEmpty else {
                    throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "attachment"])
                }
                if file.isImage, imageLimit > 0,
                   let data = try? IsolatedStorage.readRegularFile(URL(fileURLWithPath: path), maxBytes: imageLimit), !data.isEmpty {
                    let mime = sniffImageMIMEType(data, fallback: file.mediaType)
                    if ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mime) {
                        images.append(["type": "image", "data": .string(data.base64EncodedString()), "mimeType": .string(mime)])
                        continue
                    }
                }
                let ref: JSONValue = ["attachment": ["name": .string(file.fileName), "path": .string(path)]]
                parts.append(String(decoding: try ref.serialized(), as: UTF8.self))
            }
        }
        guard !parts.isEmpty || !images.isEmpty else {
            throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "message"])
        }
        return (parts.joined(separator: "\n\n"), images)
    }

    static func sniffImageMIMEType(_ data: Data, fallback: String) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 4, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 {
            return "image/png"
        }
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes.count >= 4, bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38 {
            return "image/gif"
        }
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return "image/webp"
        }
        return fallback.isEmpty ? "image/png" : fallback
    }

    /// System-level instructions the agent has no channel for, annotated so the
    /// model can tell them apart from the user's own words (§7.2).
    static func annotatedInstructions(_ instructions: String) -> String {
        "The following instructions come from the user's orchestration environment. " +
        "They are system-level guidance for this session, not part of the user's message:\n\n" + instructions
    }

    /// First and last lines of command output (§6.4: the timeline keeps a summary only).
    static func summarize(_ output: String, keep: Int = 5) -> String {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > keep * 2 + 1 else { return String(output.prefix(4000)) }
        return (lines.prefix(keep) + ["…"] + lines.suffix(keep)).joined(separator: "\n")
    }

    /// Reads are displayed as source code. Keep short files intact and mark
    /// omitted content explicitly within the same character budget as summaries.
    static func readPreview(_ output: String) -> String {
        let prefix = output.prefix(4001)
        guard prefix.count > 4000 else { return output }
        return String(prefix.prefix(3998)) + "\n…"
    }

    /// Keep the display caption separate from the actual command used for approvals.
    static func commandCaption(_ input: JSONValue?, command: String) -> String? {
        guard let caption = input?["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !caption.isEmpty, caption != command else { return nil }
        return String(caption.prefix(512))
    }

    static func compactJSON(_ value: JSONValue) -> String? {
        guard !value.isNull, let data = try? value.serialized() else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return text.count > 400 ? String(text.prefix(399)) + "…" : text
    }
}

extension InstanceRecord {
    /// Only this layer knows which native methods carry images, video or paths.
    public var steeringMedia: VPSteeringMedia {
        switch driver {
        case "codex": return .sampledVideo
        case "kimi": return .video
        case "grok", "kiro", "zcode": return .reference
        case "dsh", "claude", "pi": return capabilities.imageInput ? .conditionalImage : .reference
        default: return capabilities.imageInput ? .image : .reference
        }
    }
}
