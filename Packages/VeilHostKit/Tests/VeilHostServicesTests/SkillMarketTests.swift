import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilHostServices

struct SkillMarketTests {
    @Test func distinguishesGitHubQuotaFromInvalidSkill() throws {
        let url = try #require(URL(string: "https://api.github.com/repos/example/tools"))
        let limited = try #require(HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil,
            headerFields: ["x-ratelimit-remaining": "0", "x-ratelimit-reset": "1800000000"]))
        #expect(throws: DomainError(VPErrorCode.invalidSkill, ["reason": "github_rate_limit", "reset": "1800000000"])) {
            try GitHubSkillSource.validateResponse(limited)
        }
        let forbidden = try #require(HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil))
        #expect(throws: DomainError(VPErrorCode.invalidSkill)) { try GitHubSkillSource.validateResponse(forbidden) }
    }

    @Test func validatesManifestsAndKeepsRank() async throws {
        let market = SkillMarket(fetch: { url, _ in
            switch url {
            case "https://skills.sh/api/skills/all-time/0":
                return Data(#"""
                {"skills":[
                  {"source":"example/tools","skillId":"write","installs":99},
                  {"source":"example/tools","skillId":"write","installs":88},
                  {"source":"example/tools","skillId":"missing","installs":77},
                  {"source":"example/tools","skillId":"wrong","installs":66},
                  {"source":"example/tools","skillId":"bad","installs":55},
                  {"source":"example/tools","skillId":"read","installs":44},
                  {"source":"example/tools","skillId":"../private","installs":33},
                  {"source":"example/tools/tree/main","skillId":"other","installs":22}
                ]}
                """#.utf8)
            case "https://raw.githubusercontent.com/example/tools/HEAD/skills/read/SKILL.md":
                return Data("---\nname: read\ndescription: Read text\n---".utf8)
            case "https://raw.githubusercontent.com/example/tools/HEAD/skills/bad/SKILL.md":
                return Data("no frontmatter".utf8)
            case "https://raw.githubusercontent.com/example/tools/HEAD/skills/wrong/SKILL.md",
                 "https://raw.githubusercontent.com/example/tools/HEAD/skills/docs/write/SKILL.md":
                return Data("---\nname: write\ndescription: Write text\n---".utf8)
            case "https://raw.githubusercontent.com/example/tools/HEAD/skills/write/SKILL.md",
                 "https://raw.githubusercontent.com/example/tools/HEAD/skills/missing/SKILL.md":
                throw GitHubSkillSource.FetchError.missing
            default:
                Issue.record("Unexpected request: \(url)")
                throw GitHubSkillSource.FetchError.missing
            }
        }, folders: { _ in ["skills/docs/write"] })
        let result = try await market.list("")
        #expect(result.entries.map(\.name) == ["write", "read"])
        #expect(result.entries.first?.folder == "skills/docs/write")
        #expect(result.entries.first?.installs == 99)
        #expect(result.entries.last?.summary == "Read text")
    }

    @Test func rootManifestDoesNotNeedTreeLookup() async throws {
        let market = SkillMarket(fetch: { url, _ in
            if url.hasPrefix("https://skills.sh/") {
                return Data(#"{"skills":[{"source":"example/reader","skillId":"reader","installs":1}]}"#.utf8)
            }
            if url.contains("/HEAD/skills/") { throw GitHubSkillSource.FetchError.missing }
            #expect(url == "https://raw.githubusercontent.com/example/reader/HEAD/SKILL.md")
            return Data("---\nname: reader\ndescription: Read text\n---".utf8)
        }, folders: { _ in
            Issue.record("Unexpected tree request")
            return []
        })
        let item = try #require(await market.list("reader").entries.first)
        #expect(item.name == "reader" && item.folder.isEmpty)
    }

    @Test func pagesPreserveRank() async throws {
        let market = SkillMarket(fetch: { url, _ in
            if url.hasPrefix("https://skills.sh/") {
                let rows = (0...20).map { #"{"source":"example/tools","skillId":"item-\#($0)","installs":30}"# }
                return Data(("{\"skills\":[" + rows.joined(separator: ",") + "]}").utf8)
            }
            let name = URL(string: url)!.deletingLastPathComponent().lastPathComponent
            return Data("---\nname: \(name)\ndescription: Test\n---".utf8)
        })
        let first = try await market.list("")
        #expect(first.entries.count == 20 && first.hasMore_p)
        let last = try await market.list("", page: 1)
        #expect(last.entries.map(\.name) == ["item-20"])
        #expect(!last.hasMore_p)
        #expect(try await market.list("", page: 2).entries.isEmpty)
    }

    @Test func searchEncodesOnlySubmittedQuery() async throws {
        let market = SkillMarket(fetch: { url, _ in
            #expect(url == "https://skills.sh/api/search?q=C%2B%2B%20%26%20docs&limit=50")
            return Data(#"{"skills":[]}"#.utf8)
        })
        #expect(try await market.list(" C++ & docs ").entries.isEmpty)
        await #expect(throws: DomainError.self) { try await market.list("a") }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_SKILL_MARKET"] == "1"))
    func liveMarket() async throws {
        let market = SkillMarket()
        let popular = try await market.list("")
        print("Popular skills", popular.entries.map(\.name))
        #expect(!popular.entries.isEmpty)
        for page: UInt32 in 1...4 {
            let more = try await market.list("", page: page)
            print("Popular page", page, more.entries.map(\.name))
            #expect(!more.entries.isEmpty)
        }
        let search = try await market.list("find-skills")
        let item = try #require(search.entries.first { $0.name == "find-skills" && $0.source == "vercel-labs/skills" })
        let source = try GitHubSkillSource("https://github.com/\(item.source)/tree/HEAD/\(item.folder)")
        let info = try await source.discover()
        #expect(info.githubFolders.contains(item.folder))
        let package = try await source.download(.init(revision: info.latestVersion, version: ""), selected: item.folder)
        defer { package.discard() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let skill = try SkillPackages(root: root).importPackage(package.directory.path, id: UUID().uuidString)
        #expect(skill.name == item.name)
    }
}
