import Testing
@testable import VeilSurfaces

@Suite struct BrowserFailureContentTests {
    @Test func staleSnapshotFailureIncludesFreshSnapshotAndEpoch() {
        let snap = "- link \"BotFather\" [@3]"
        let result = BrowserToolResult.failure("stale_snapshot", ["epoch": JSON(5)], snapshot: snap)
        #expect(result.isError)
        #expect(result.text?.contains(snap) == true)
        #expect(result.text?.contains("epoch 5") == true)
        #expect(result.text?.contains("No steps were executed") == true)
        #expect(result.text?.hasSuffix(snap) == true)
    }

    @Test func staleSnapshotGuidanceDoesNotPromiseSnapshotWhenNoneIncluded() {
        let noSnap = BrowserCatalog.guidance("stale_snapshot", details: ["epoch": JSON(7)], snapshotIncluded: false)
        #expect(noSnap.contains("epoch 7"))
        #expect(!noSnap.contains("snapshot below"))
        #expect(noSnap.contains("css="))

        let generic = BrowserCatalog.guidance("stale_snapshot")
        #expect(generic.contains("veil_browser_snapshot"))
    }

    @Test func failureGuidanceReceivesStepFailureDetails() {
        // Loopback navigation refusals carry a dedicated hint only when details reach guidance.
        let hint = BrowserCatalog.guidance("navigation_failed", details: ["reason": "net::ERR_CONNECTION_REFUSED", "url": "http://127.0.0.1:4173/x"])
        #expect(hint.contains("veil_browser_preview"))
    }
}
