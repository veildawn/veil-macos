import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilHostServices

@Suite struct SummaryModelTests {
    @Test func excerptsPreserveOutcomeAndCharacterBoundaries() {
        let short = "完成。"
        #expect(ThreadSummaryText.excerpt(short) == short)
        let long = "修复搜索" + String(repeating: "测试👩🏽‍💻", count: 1500) + "仍无法部署"
        let excerpt = ThreadSummaryText.excerpt(long)
        #expect(excerpt.hasPrefix("修复搜索"))
        #expect(excerpt.hasSuffix("仍无法部署"))
        #expect(excerpt.utf8.count <= 3200)
    }

    @Test func modeChangesNeverInstallWeights() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start()
        let client = try await fixture.client()
        for mode in ["apple", "qwen", "off", "utility", "device"] {
            let settings: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with {
                $0.settings.summaryMode = mode
            })
            #expect(settings.summaryMode == mode)
            #expect(settings.summaryModelState == "missing")
        }
        let model = host.context.summaryModel
        #expect(await model.generate("test", limit: 48) == nil)
        let file = await model.file
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: file)
        #expect(await model.generate("test", limit: 48) == nil)
        #expect(await model.state == "failed")
        let settings: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with {
            $0.installSummaryModel = false
        })
        #expect(settings.summaryMode == "device")
        #expect(settings.summaryModelState == "missing")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        client.close()
        await host.shutdown()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TEST_QWEN"] != nil))
    func localGeneration() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["VEIL_TEST_QWEN"])
        let file = URL(fileURLWithPath: path)
        try #require(try await SummaryModel.verified(file))
        let runner = SummaryInference()
        let request = "修复搜索页面的筛选条件丢失问题"
        let title = try await runner.generate(file: file, prompt: ThreadSummaryText.titlePrompt(request), limit: 48)
        #expect(title?.contains("搜索") == true)
        let prompt = ThreadSummaryText.completionPrompt(request: "修复搜索页面的筛选问题",
                                                        reply: "已修复搜索筛选，测试通过。部署失败，缺少权限。")
        let result = try await runner.generate(file: file, prompt: prompt, limit: 128)
        let parsed = try #require(result.flatMap(ThreadSummaryText.parse))
        #expect(parsed.1.contains("权限"))
        await runner.unload()
    }
}
