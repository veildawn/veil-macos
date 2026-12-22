import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
@testable import VeilHostServices

@Suite(.serialized) struct ThreadReadToolTests {
    @Test func threadReadSupportsOwnPagingSearchThreadRefsAndDeniesUnrelatedThreads() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var cfg = fixture.configuration()
        cfg.keepAwakeBackend = nil
        let host = try await VeilHost.start(cfg)
        try await host.probeProviders()
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replayID = try #require(providers.providers.first { $0.driver == "replay" }).id

        let long = "Beta " + String(repeating: "测👩🏽‍💻e\u{301}", count: 2300) + "final constraint"
        // 1. Create a referenced thread with multiple messages.
        let refThreadRes: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = replayID }
            $0.title = "Parser notes"
            $0.initialMessage = .with { $0.text = "Alpha needle token" }
        })
        let refThreadID = try #require(ThreadID(validating: refThreadRes.threadID))
        let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = refThreadID.rawValue
            $0.message = .with { $0.text = long }
        })

        // 2. Create an unrelated thread.
        let otherRes: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = replayID }
            $0.initialMessage = .with { $0.text = "Top secret unrelated" }
        })
        let otherThreadID = try #require(ThreadID(validating: otherRes.threadID))

        // 3. Create the caller thread referencing `refThreadID` via `@thread`.
        let callerRes: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = replayID }
            $0.initialMessage = .with {
                $0.text = "Inspect referenced thread"
                $0.threadRefs = [refThreadID.rawValue]
            }
        })
        let callerThreadID = try #require(ThreadID(validating: callerRes.threadID))
        defer { client.close() }

        let mcp = try #require(host.context.mcp)
        func callTool(_ args: [String: Any], as caller: ThreadID? = nil) async throws -> JSONValue {
            let endpoint = mcp.issue(for: caller ?? callerThreadID)
            defer { mcp.revoke(endpoint.token) }
            let url = try #require(URL(string: endpoint.url))
            let port = try #require(url.port)
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
            req.setValue("127.0.0.1:\(port)", forHTTPHeaderField: "Host")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: [String: Any] = [
                "jsonrpc": "2.0",
                "method": "tools/call",
                "id": 1,
                "params": ["name": "veil_thread_read", "arguments": args],
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let config = URLSessionConfiguration.ephemeral
            config.connectionProxyDictionary = [:]
            let (data, _) = try await URLSession(configuration: config).data(for: req)
            return try JSONValue.parse(data)
        }

        // Own thread read succeeds.
        let own = try await callTool([:])
        let ownText = own["result"]?["content"]?.array?.first?["text"]?.string ?? ""
        let ownJSON = try JSONValue.parse(Data(ownText.utf8))
        #expect(ownJSON["ok"]?.bool == true)
        #expect(ownJSON["entries"]?.array?.contains { $0["thread_refs"]?.array?.first?.string == refThreadRes.threadID } == true)

        // Referenced thread paging + query succeeds.
        let refPage1 = try await callTool(["thread_id": "@" + refThreadID.rawValue, "limit": 1])
        let refPage1JSON = try JSONValue.parse(Data((refPage1["result"]?["content"]?.array?.first?["text"]?.string ?? "").utf8))
        #expect(refPage1JSON["ok"]?.bool == true)
        #expect(refPage1JSON["title"]?.string == "Parser notes")
        #expect(refPage1JSON["entries"]?.array?.count == 1)
        #expect(refPage1JSON["has_more"]?.bool == true)
        let nextBefore = try #require(refPage1JSON["next_before_ordinal"]?.int)

        let refPage2 = try await callTool(["thread_id": refThreadID.rawValue, "before_ordinal": nextBefore, "query": "needle"])
        let refPage2JSON = try JSONValue.parse(Data((refPage2["result"]?["content"]?.array?.first?["text"]?.string ?? "").utf8))
        #expect(refPage2JSON["ok"]?.bool == true)
        let texts = (refPage2JSON["entries"]?.array ?? []).compactMap { $0["text"]?.string }
        #expect(texts.contains { $0.contains("Alpha needle token") })

        // A match beyond the preview still leads to every scalar of the original.
        func readEntry(_ arguments: [String: Any]) async throws -> JSONValue {
            let response = try await callTool(arguments)
            let text = try #require(response["result"]?["content"]?.array?.first?["text"]?.string)
            let payload = try JSONValue.parse(Data(text.utf8))
            return try #require(payload["entries"]?.array?.first)
        }
        var entry = try await readEntry(["thread_id": refThreadID.rawValue, "query": "final constraint"])
        let ordinal = try #require(entry["ordinal"]?.int)
        var recovered = try #require(entry["text"]?.string)
        #expect(entry["text_truncated"]?.bool == true)
        var offset: Int64 = 0
        while let next = entry["next_text_offset"]?.int {
            try #require(next > offset)
            offset = next
            entry = try await readEntry(["thread_id": refThreadID.rawValue, "ordinal": ordinal, "text_offset": offset])
            recovered += try #require(entry["text"]?.string)
        }
        #expect(entry["text_truncated"]?.bool == false)
        #expect(recovered.utf8.elementsEqual(long.utf8))
        for args: [String: Any] in [["text_offset": 1], ["ordinal": ordinal, "text_offset": -1],
                                   ["ordinal": ordinal, "text_offset": Int.max], ["ordinal": 0],
                                   ["thread_id": otherThreadID.rawValue, "ordinal": 1]] {
            let invalid = try await callTool(args)
            #expect(invalid["result"]?["isError"]?.bool == true)
        }

        // Unrelated thread is denied.
        let denied = try await callTool(["thread_id": otherThreadID.rawValue])
        #expect(denied["result"]?["isError"]?.bool == true)
        let deniedText = denied["result"]?["content"]?.array?.first?["text"]?.string ?? ""
        #expect(deniedText.contains("access denied"))

        // The fork sees the original reference, but not a later one on its parent.
        let fork: VPThreadCreateResponse = try await client.call(.threadFork, VPThreadForkRequest.with {
            $0.sourceThreadID = callerRes.threadID
        })
        let forkID = try #require(ThreadID(validating: fork.threadID))
        let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = callerRes.threadID
            $0.message = .with { $0.text = "Later reference"; $0.threadRefs = [otherRes.threadID] }
        })
        let inherited = try await callTool(["thread_id": refThreadRes.threadID], as: forkID)
        #expect(inherited["result"]?["isError"]?.bool == false)
        let later = try await callTool(["thread_id": otherRes.threadID], as: forkID)
        #expect(later["result"]?["isError"]?.bool == true)

        await host.shutdown()
    }
}
