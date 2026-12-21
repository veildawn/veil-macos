import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
@testable import VeilHostServices

@Suite struct SummaryModelTests {
    @Test func excerptsPreserveOutcomeAndCharacterBoundaries() {
        #expect(ThreadSummaryText.parse("重复标题\n重复标题") == nil)
        let short = "完成。"
        #expect(ThreadSummaryText.excerpt(short) == short)
        let long = "修复搜索" + String(repeating: "测试👩🏽‍💻", count: 1500) + "仍无法部署"
        let excerpt = ThreadSummaryText.excerpt(long)
        #expect(excerpt.hasPrefix("修复搜索"))
        #expect(excerpt.hasSuffix("仍无法部署"))
        #expect(excerpt.utf8.count <= 3200)
    }

    @Test func repairPrefillsOnlyTheRequestAndRetainsTheBlocker() throws {
        let reply = "修复完成。\r\n  测试通过。\n\t部署失败，缺少权限。"
        let repair = try #require(ThreadSummaryText.repairPrompt(
            request: "/skill:review 请帮我修复 deepseek 登录", reply: reply, previous: nil
        ))
        #expect(repair.prefill == "修复 deepseek 登录\n")
        #expect(repair.prompt.hasSuffix("修复完成。 测试通过。 部署失败，缺少权限。"))
        #expect(ThreadSummaryText.repairPrompt(request: "  ", reply: reply, previous: nil) == nil)
        let echo = try #require(ThreadSummaryText.repairPrompt(
            request: "修复 deepseek 登录", reply: reply, previous: "修复登录\n修复登录"
        ))
        #expect(echo.prefill == repair.prefill)
        #expect(!echo.prompt.contains("The title is provided."))
        #expect(repair.prompt.contains("The title is provided."))
        #expect(ThreadSummaryText.parse(repair.prefill) == nil)
        #expect(ThreadSummaryText.parse(repair.prefill + "修复完成。\n部署失败。") == nil)
    }

    @Test func skillPrefixesKeepOnlyTheRequirement() {
        let request = "修复 deepseek 登录"
        for prefix in ["/review ", "$review ", "/skill:review\n", "[$review](/example/skills/review/SKILL.md) ",
                       "<skill name=\"review\">\nInstructions\n</skill>\n", " /review $check\n"] {
            #expect(ThreadSummaryText.requirement(prefix + request, skills: ["review", "check"]) == request)
        }
        #expect(ShortTitleFormatter.make(from: "/skill:review 请帮我修复登录") == "修复登录")
        #expect(ShortTitleFormatter.make(from: "<skill name=\"check\">instructions</skill>") == nil)
        #expect(ShortTitleFormatter.make(from: "<skill name=\"check\">partial") == nil)
    }

    @Test func ambiguousTokensAndDirectoriesSurvive() {
        let skills: Set<String> = ["tmp", "review", "home", "path"]
        for request in ["/tmp 检查剩余空间", "/tmp/cache 清理缓存", "/review 目录里有什么",
                        "/review 下的文件", "/unknown 改进搜索", "$HOME 检查配置", "$PATH 是否正确",
                        "看看 /review 的用法", "/review/subdir 目录不存在", "[$review](https://example.com) 链接"] {
            #expect(ThreadSummaryText.requirement(request, skills: skills) == request)
        }
        #expect(ThreadSummaryText.requirement("/review 检查 /tmp", skills: skills) == "检查 /tmp")
        #expect(ThreadSummaryText.displayTitle("检查空间", request: "/tmp 检查空间") == "/tmp 检查空间")
    }

    @Test func workspaceSkillFallbackUsesTheProjectCatalog() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }
        let _: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with {
            $0.settings.summaryMode = "off"
        })
        let repo = try await fixture.repository()
        let directory = URL(fileURLWithPath: repo).appendingPathComponent(".agents/skills/review-docs")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("Check the document.".utf8).write(to: directory.appendingPathComponent("SKILL.md"))
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(providers.providers.first { $0.driver == "replay" })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = instance.id }
        })
        let id = try #require(ThreadID(validating: created.threadID))
        for (input, expected) in [("/review-docs 检查说明", "检查说明"), ("/tmp 检查说明", "/tmp 检查说明"),
                                  ("/unknown 检查说明", "/unknown 检查说明")] {
            let result = await host.context.generateImmediateTitle(threadID: id, taskID: nil, prompt: input)
            guard case let .titleReady(_, _, title) = result else {
                Issue.record("Missing fallback title")
                continue
            }
            #expect(title == expected)
        }
    }

    @Test func summaryAdapterIsBundled() throws {
        let adapter = try #require(HostBundle.resource("Qwen3.5-0.8B-Summary", extension: "gguf"))
        let data = try Data(contentsOf: adapter, options: .mappedIfSafe)
        #expect(data.starts(with: "GGUF".utf8))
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
        let spelling = "微调现有 Qwen 他会把 deepseek 改成 深度seek"
        let immediate = try #require(try await runner.generate(
            file: file, prompt: ThreadSummaryText.titlePrompt(spelling), limit: 48
        ))
        #expect(immediate.contains("deepseek"))
        #expect(!immediate.contains("深度seek"))
        let completion = ThreadSummaryText.completionPrompt(
            request: spelling, reply: "已给 Qwen 增加保留 deepseek 拼写的样本，还未训练。"
        )
        let generated = try await runner.generate(file: file, prompt: completion, limit: 128)
        let (finalTitle, summary) = try #require(generated.flatMap(ThreadSummaryText.parse))
        #expect(finalTitle.contains("deepseek"))
        #expect(summary.contains("deepseek"))
        #expect(!finalTitle.contains("深度seek") && !summary.contains("深度seek"))
        let repair = try #require(ThreadSummaryText.repairPrompt(
            request: "Fix login", reply: "Fixed login.\nTests passed.\nDeploy blocked due to missing permissions.",
            previous: "Fix login\nFixed login.\nDeploy blocked due to missing permissions."
        ))
        let repaired = try await runner.generate(file: file, prompt: repair.prompt, limit: 128, prefill: repair.prefill)
        let outcome = try #require(repaired.flatMap(ThreadSummaryText.parse))
        #expect(outcome.0 == "Fix login")
        #expect(outcome.1.lowercased().contains("fixed login"))
        #expect(outcome.1.contains("permissions"))
        let overBudget = try await runner.generate(file: file, prompt: repair.prompt, limit: 1, prefill: repair.prefill)
        #expect(overBudget == nil)
        await runner.unload()
    }
}
