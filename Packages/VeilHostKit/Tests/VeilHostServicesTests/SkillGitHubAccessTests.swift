import Foundation
import Testing
import VeilClientRuntime
import VeilTransport
import VeilEngine
import VeilProtocol
@testable import VeilHostServices

struct SkillGitHubAccessTests {
    private func header(_ access: SkillGitHubAccess, _ address: String = "https://api.github.com/user") throws -> String? {
        var request = URLRequest(url: try #require(URL(string: address)))
        try access.authorize(&request)
        return request.value(forHTTPHeaderField: "Authorization")
    }

    @Test func verifiesBeforeReplacingAndCanRemove() async throws {
        let access = SkillGitHubAccess(vault: InMemorySecretVault())
        #expect(try !access.configured)
        #expect(try header(access) == nil)
        try await access.change(.with { $0.token = "  example-value\n" }) { candidate in
            let incoming = try header(candidate)
            let existing = try header(access)
            #expect(incoming == "Bearer example-value")
            #expect(existing == nil)
        }
        #expect(try access.configured)
        await #expect(throws: DomainError.self) {
            try await access.change(.with { $0.token = "new-value" }) { _ in
                throw DomainError(VPErrorCode.invalidSkill)
            }
        }
        #expect(try header(access) == "Bearer example-value")
        try await access.change(.with { $0.token = "replacement" }) { _ in }
        #expect(try header(access) == "Bearer replacement")
        try await access.change(.with { $0.remove = true })
        #expect(try !access.configured)
        #expect(try header(access) == nil)
    }

    @Test func hostReportsOnlyStatusAndAllowsRemovalFromMac() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let vault = InMemorySecretVault(["api.github.com": "example-value"])
        var configuration = fixture.configuration()
        configuration.skillGitHubVault = vault
        let host = try await VeilHost.start(configuration)
        let other = try await fixture.client()
        await #expect(throws: VPRemoteError.self) {
            _ = try await other.call(.skillTokenSet, .with { $0.remove = true })
        }
        other.close()
        let (a, b) = InMemoryTransport.pair()
        host.serve(a)
        let client = VPClient(transport: b)
        _ = try await client.handshake(kind: .macApp, appVersion: "test")
        let before = try await client.call(.skillTokenStatusGet)
        #expect(before.configured)
        let removed = try await client.call(.skillTokenSet, .with { $0.remove = true })
        #expect(!removed.configured)
        #expect(try vault.listNames().isEmpty)
        client.close()
        await host.shutdown()
    }

    @Test func onlySendsToGitHubAPI() async throws {
        let access = SkillGitHubAccess(vault: InMemorySecretVault())
        try await access.change(.with { $0.token = "example-value" }) { _ in }
        #expect(try header(access, "https://api.github.com/repos/example/tools/commits/HEAD") != nil)
        for url in ["http://api.github.com/user", "https://api.github.com:8443/user", "https://api.github.com.example.org/user",
                    "https://skills.sh/api/search", "https://raw.githubusercontent.com/example/tools/HEAD/SKILL.md",
                    "https://github.com/example/tools", "https://codeload.github.com/example/tools"] {
            #expect(try header(access, url) == nil)
        }
    }

    @Test func rejectsUnsafeValuesBeforeSending() async throws {
        let access = SkillGitHubAccess(vault: InMemorySecretVault())
        for value in [" ", "example\nvalue", "api key", String(repeating: "a", count: 513)] {
            await #expect(throws: DomainError.self) {
                try await access.change(.with { $0.token = value }) { _ in Issue.record("Unexpected request") }
            }
        }
        #expect(try !access.configured)
    }
}
