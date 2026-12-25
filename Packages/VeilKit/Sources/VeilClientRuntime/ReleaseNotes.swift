import Foundation

extension ReleaseCheck {
    var notesURL: URL {
        URL(string: "https://api.github.com/repos/\(repository)/releases/tags/v\(version)")!
    }

    /// Read the public release for this installation, independently of Sparkle's latest feed.
    public func releaseNotes(chinese: Bool) async throws -> String? {
        var request = URLRequest(url: notesURL, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Veil/\(version)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        return try parseNotes(data, status: (response as? HTTPURLResponse)?.statusCode, chinese: chinese)
    }

    func parseNotes(_ data: Data, status: Int?, chinese: Bool) throws -> String? {
        struct Release: Decodable {
            let tag_name: String
            let body: String?
        }
        if status == 404 { return nil }
        guard status == 200 else { throw URLError(.badServerResponse) }
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard release.tag_name == "v\(version)" else { throw URLError(.badServerResponse) }
        guard let body = release.body?.trimmingCharacters(in: .whitespacesAndNewlines),
              !body.isEmpty else { return nil }

        // AGENTS.md: Chinese then English, each with a heading and one contiguous list.
        // Preserve unstructured releases instead of guessing where to cut them.
        let lines = body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let headings = lines.indices.filter { lines[$0].hasPrefix("## ") }
        guard headings.count == 2, headings[0] == 0,
              lines[0].unicodeScalars.contains(where: { $0.properties.isIdeographic }),
              !lines[headings[1]].unicodeScalars.contains(where: { $0.properties.isIdeographic }) else { return body }
        let start = headings[chinese ? 0 : 1]
        let content = lines.dropFirst(start + 1).drop(while: { $0.trimmingCharacters(in: .whitespaces).isEmpty })
        guard content.first?.hasPrefix("- ") == true else { return body }
        let list = content.prefix { line in
            (line.hasPrefix("- ") || line.hasPrefix("  ") || line.hasPrefix("\t")) &&
                !line.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return lines[start] + "\n\n" + list.joined(separator: "\n")
    }
}
