import Foundation
import VeilEngine
import VeilProtocol

/// The directory supplies ranking only. Both identity and description come
/// from the public manifest, parsed by the same code as a local import.
actor SkillMarket {
    typealias Fetch = @Sendable (String, Int) async throws -> Data
    typealias Folders = @Sendable (GitHubSkillSource) async throws -> [String]

    private struct Page: Decodable {
        struct Hit: Decodable {
            let source, skillId: String
            let installs: UInt64
        }
        let skills: [Hit]
    }

    private let fetch: Fetch
    private let trees: Trees

    private struct Ranking {
        let expires = Date().addingTimeInterval(1800)
        let hits: [Page.Hit]
        var pages: [UInt32: VPSkillMarketResponse] = [:]
    }
    private var popular: Ranking?

    init(access: SkillGitHubAccess) {
        self.init(folders: { source in
            try await GitHubSkillSource(source.address, access: access).skillFolders(at: .init(revision: "HEAD", version: ""))
        })
    }

    init(fetch: @escaping Fetch = { try await GitHubSkillSource.fetch($0, limit: $1, timeout: 10) },
         folders: @escaping Folders = { try await $0.skillFolders(at: .init(revision: "HEAD", version: "")) }) {
        self.fetch = fetch
        self.trees = Trees(load: folders)
    }

    func list(_ input: String, page: UInt32 = 0) async throws -> VPSkillMarketResponse {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.isEmpty || (query.count >= 2 && query.utf8.count <= 512) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "query"])
        }
        let ranking = try await ranking(for: query)
        if let cached = ranking.pages[page] { return cached }
        let hits = ranking.hits.dropFirst(Int(page) * 20).prefix(20)

        // Bound concurrent downloads and restore the directory order afterwards.
        typealias ResultRow = (rank: Int, entry: VPSkillMarketEntry?, failed: Bool)
        let results = await withTaskGroup(of: ResultRow.self) { group in
            var rows: [ResultRow] = []
            for (index, hit) in hits.enumerated() {
                if index >= 6, let result = await group.next() { rows.append(result) }
                if Task.isCancelled { break }
                group.addTask { [fetch, trees] in
                    do { return (index, try await Self.resolve(hit, trees: trees, fetch: fetch), false) }
                    catch { return (index, nil, true) }
                }
            }
            for await result in group { rows.append(result) }
            return rows
        }
        try Task.checkCancellation()
        let entries = results.sorted { $0.rank < $1.rank }.compactMap(\.entry)
        if entries.isEmpty && results.contains(where: \.failed) { throw DomainError(VPErrorCode.invalidSkill) }
        let response = VPSkillMarketResponse.with {
            $0.entries = entries
            $0.hasMore_p = hits.endIndex < ranking.hits.count
        }
        if query.isEmpty && !entries.isEmpty && popular?.expires == ranking.expires {
            popular?.pages[page] = response
        }
        return response
    }

    private func ranking(for query: String) async throws -> Ranking {
        if query.isEmpty, let popular, popular.expires > Date() { return popular }
        var url = URLComponents()
        url.scheme = "https"
        url.host = "skills.sh"
        url.path = query.isEmpty ? "/api/skills/all-time/0" : "/api/search"
        if !query.isEmpty {
            url.queryItems = [.init(name: "q", value: query), .init(name: "limit", value: "50")]
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let address = url.string else { throw DomainError(VPErrorCode.invalidSkill) }
        let data = try await fetch(address, 1 << 20)
        let page = try JSONDecoder().decode(Page.self, from: data)
        var seen = Set<String>()
        let hits = page.skills.filter { hit in
            guard let source = try? GitHubSkillSource("https://github.com/" + hit.source),
                  source.repo == hit.source else { return false }
            return hit.skillId.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_.-]{0,99}/) != nil &&
                seen.insert((query.isEmpty ? hit.skillId : "\(hit.source)/\(hit.skillId)").lowercased()).inserted
        }.prefix(100)
        let ranking = Ranking(hits: Array(hits))
        if query.isEmpty { popular = ranking }
        return ranking
    }

    private static func resolve(_ hit: Page.Hit, trees: Trees, fetch: Fetch) async throws -> VPSkillMarketEntry? {
        guard let source = try? GitHubSkillSource("https://github.com/" + hit.source),
              source.repo == hit.source else { return nil }
        let base = URL(string: "https://raw.githubusercontent.com/\(source.repo)/HEAD")!
        func manifest(_ folder: String) async throws -> VPSkillMarketEntry? {
            let url = base.appendingPathComponent(folder).appendingPathComponent("SKILL.md")
            let data = try await fetch(url.absoluteString, 512 << 10)
            guard let text = String(data: data, encoding: .utf8),
                  let parsed = SkillPackages.parseFrontmatter(text),
                  parsed.name.lowercased() == hit.skillId.lowercased() else { return nil }
            return .with {
                $0.source = source.repo
                $0.folder = folder
                $0.name = parsed.name
                $0.summary = String(parsed.summary.prefix(1000))
                $0.installs = hit.installs
            }
        }
        // Most skills use this path. Only spend GitHub API quota on other layouts.
        let common = "skills/" + hit.skillId
        do { return try await manifest(common) }
        catch GitHubSkillSource.FetchError.missing {
            let rootCandidate = source.repo.split(separator: "/").last?.lowercased() == hit.skillId.lowercased()
            if rootCandidate {
                do { if let root = try await manifest("") { return root } }
                catch GitHubSkillSource.FetchError.missing { /* Also check nested skills. */ }
            }
            let paths = try await trees.paths(source)
            guard let folder = paths.first(where: { $0.split(separator: "/").last?.lowercased() == hit.skillId.lowercased() })
                    ?? paths.first(where: { !rootCandidate && $0.isEmpty }) else { return nil }
            guard folder != common else { return nil }
            return try await manifest(folder)
        }
    }

    /// Share one fallback tree lookup across hits from the same repository.
    private actor Trees {
        let load: Folders
        private var pending: [String: (expires: Date, task: Task<[String], Error>)] = [:]
        init(load: @escaping Folders) { self.load = load }

        func paths(_ source: GitHubSkillSource) async throws -> [String] {
            let now = Date()
            pending = pending.filter { $0.value.expires > now }
            let key = source.repo.lowercased()
            if let cached = pending[key] { return try await cached.task.value }
            // Reserve anonymous GitHub API capacity for installs and updates.
            guard pending.count < 24 else { return [] }
            let task = Task { try await load(source) }
            pending[key] = (now.addingTimeInterval(3600), task)
            do { return try await task.value }
            catch {
                pending[key] = nil
                throw error
            }
        }
    }
}

extension AgentLibrary {
    func changeSkillToken(_ request: VPSkillTokenRequest) async throws -> VPSkillTokenStatus {
        guard !changingSkillToken else { throw DomainError(VPErrorCode.libraryConflict) }
        changingSkillToken = true
        defer { changingSkillToken = false }
        try await skillAccess.change(request)
        // Drop partial rankings and anonymous tree lookups after changing credentials.
        skillMarket = SkillMarket(access: skillAccess)
        return .with { $0.configured = !request.remove }
    }
}
