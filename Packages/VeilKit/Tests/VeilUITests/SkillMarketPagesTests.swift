import Testing
import VeilProtocol
import VeilUI

struct SkillMarketPagesTests {
    private func response(_ names: [String], more: Bool = false) -> VPSkillMarketResponse {
        .with {
            $0.entries = names.map { name in
                .with { $0.name = name; $0.source = "example/tools" }
            }
            $0.hasMore_p = more
        }
    }

    @Test func repeatedScrollAndOverlappingResultsPreserveOrder() {
        var pages = SkillMarketPages()
        let first = pages.request
        pages.receive(response(["a", "b"], more: true), for: first)
        pages.advance(after: first)
        pages.advance(after: first)
        pages.advance(after: pages.request)
        #expect(pages.request.page == 1)
        pages.receive(response(["b", "c"]), for: pages.request)
        pages.advance(after: pages.request)
        #expect(pages.phase == .complete)
        #expect(pages.items.map(\.name) == ["a", "b", "c"])
    }

    @Test func retryKeepsPreviousResultsAndRejectsStaleCallbacks() {
        var pages = SkillMarketPages()
        pages.search("docs")
        pages.receive(response(["reader"], more: true), for: pages.request)
        pages.advance(after: pages.request)
        let failed = pages.request
        pages.receive(nil, for: failed)
        pages.advance(after: failed)
        #expect(pages.phase == .failed)
        pages.retry()
        #expect(pages.request.query == "docs" && pages.request.page == 1)
        pages.receive(response(["stale"]), for: failed)
        pages.receive(response(["writer"]), for: pages.request)
        #expect(pages.items.map(\.name) == ["reader", "writer"])
    }

    @Test func emptyIntermediatePageAndRepeatedQueries() {
        var pages = SkillMarketPages()
        let first = pages.request
        pages.receive(response([], more: true), for: first)
        pages.advance(after: first)
        let second = pages.request
        pages.search("docs")
        pages.search("")
        pages.receive(response(["late"]), for: first)
        pages.receive(nil, for: second)
        #expect(pages.phase == .loading && pages.items.isEmpty)
        pages.receive(response([]), for: pages.request)
        #expect(pages.phase == .complete)
    }
}
