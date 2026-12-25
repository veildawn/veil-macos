import Foundation
import SwiftUI
import VeilProtocol

/// Semantic presentation, icon mapping, and expandable detail rendering for
/// tool calls in the conversation timeline and right-side sources panel.
public enum ToolCallPresentation {
    public enum ToolCategory: Equatable, Sendable {
        case browser
        case host
        case read
        case fileSearch
        case codeSearch
        case webSearch
        case webFetch
        case builtin
        case external
    }

    enum BuiltinTool: Equatable, Sendable {
        case shellRead
        case shellWrite
        case shellStop
        case mcpListTools(server: String?)
        case toolSearch
        case skill(name: String?)
        case imageView(path: String?)
        case imageGeneration
        case retry
        case todoRead
        case todoWrite
        case planModeEnter
        case planModeExit
    }

    enum StepFamily: Hashable {
        case click, fill, press, scroll, hover, select, upload, dialog, wait, download, pointer
    }

    static func viewedImageURL(for item: VPItem, context: MarkdownMediaContext) -> URL? {
        // Imported history renders its own attachments, not paths from another machine.
        guard item.kind == .toolCall, !item.turnID.isEmpty, item.status == .completed,
              case let .imageView(path?) = builtinTool(for: item.toolCall), !item.isEffectivelyFailed,
              !path.contains(":"), let url = MarkdownMedia.localFileURL(path, context: context),
              MarkdownMedia.Kind(url) == .image else { return nil }
        return url
    }

    /// Codex reports either the saved image path or a failure in the result summary.
    public static func generatedImageURL(for item: VPItem) -> URL? {
        guard item.kind == .toolCall, item.status == .completed,
              builtinTool(for: item.toolCall) == .imageGeneration else { return nil }
        let path = item.toolCall.resultSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains(where: \.isNewline) else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard ["png", "jpg", "jpeg", "webp", "heic", "gif"].contains(url.pathExtension.lowercased()) else { return nil }
        return url
    }

    public static func icon(for tool: VPToolCallInfo) -> String {
        switch category(for: tool) {
        case .browser, .webFetch, .webSearch:
            return "globe"
        case .read:
            return "eye"
        case .fileSearch, .codeSearch:
            return "magnifyingglass"
        case .host:
            let canonical = canonicalVeilTool(server: tool.server, tool: tool.tool) ?? tool.tool
            switch canonical {
            case "veil_thread_read": return "bubble.left.and.text.bubble.right"
            case "veil_wait_start", "veil_wait_list", "veil_wait_cancel", "veil_wait_transfer": return "clock"
            case "veil_window_run": return "gauge.with.needle"
            case "veil_share", "veil_share_show": return "square.and.arrow.up"
            case "veil_work_create", "veil_work_list", "veil_work_update", "veil_work_slots": return "checklist"
            case "veil_schedule_create", "veil_schedule_list", "veil_schedule_update", "veil_schedule_delete": return "calendar.badge.clock"
            case "veil_secret_exec": return "lock.shield"
            case "veil_device_mac_capture_status": return "display"
            case "veil_device_list", "veil_device_open", "veil_device_screenshot",
                 "veil_device_snapshot", "veil_device_input", "veil_device_logs":
                return "iphone"
            default: return "square.stack"
            }
        case .builtin:
            switch builtinTool(for: tool) {
            case .shellRead, .shellWrite, .shellStop:
                return "terminal"
            case .mcpListTools:
                return "puzzlepiece.extension"
            case .toolSearch:
                return "magnifyingglass"
            case .skill:
                return "sparkles"
            case .imageView:
                return "photo"
            case .imageGeneration:
                return "wand.and.stars"
            case .retry:
                return "arrow.clockwise"
            case .todoRead, .todoWrite:
                return "checklist"
            case .planModeEnter, .planModeExit:
                return "list.bullet.clipboard"
            case nil:
                return "wrench.and.screwdriver"
            }
        case .external:
            return "wrench.and.screwdriver"
        }
    }

    public static func sourceEntry(for tool: VPToolCallInfo) -> (key: String, icon: String, label: String) {
        switch category(for: tool) {
        case .browser:
            return ("tool:veil_browser", "globe", VeilLabels.string("tool.source.browser"))
        case .host:
            let canonical = canonicalVeilTool(server: tool.server, tool: tool.tool) ?? tool.tool
            return ("tool:\(canonical)", icon(for: tool), label(for: tool, status: .completed))
        case .webSearch:
            if let query = webSearchQuery(for: tool) {
                return ("web:\(query)", "globe", query)
            }
            return ("tool:websearch", "globe", label(for: tool, status: .completed))
        case .webFetch:
            let display = label(for: tool, status: .completed)
            return ("tool:webfetch:\(display)", icon(for: tool), display)
        case .read, .fileSearch, .codeSearch, .builtin:
            let display = label(for: tool, status: .completed)
            return ("tool:\(rawIdentifier(tool)):\(display)", icon(for: tool), display)
        case .external:
            let display = externalDisplayName(tool)
            return ("tool:\(rawIdentifier(tool))", icon(for: tool), display)
        }
    }

    static func target(for tool: VPToolCallInfo, workspaceRoot: String?) -> String? {
        let target: String?
        switch category(for: tool) {
        case .read:
            target = readFilePath(for: tool).map { ActivityPathFormatter.relative($0, workspaceRoot: workspaceRoot) }
        case .fileSearch:
            target = extractFileSearchArgument(from: tool.argumentsSummary, workspaceRoot: workspaceRoot)
        case .codeSearch:
            target = extractCodeSearchArgument(from: tool.argumentsSummary) ?? titleEmbeddedSearchQuery(tool.tool)
        case .webSearch:
            target = webSearchQuery(for: tool)
        case .external:
            target = nil
        default: return nil
        }
        if let target, !target.isEmpty { return target }
        let name = externalDisplayName(tool)
        return name.isEmpty ? nil : name
    }

    public static func label(for tool: VPToolCallInfo, status: VPItemStatus, workspaceRoot: String? = nil) -> String {
        let running = status == .inProgress
        let failed = !running && (status == .failed || (status == .completed && resultIndicatesFailure(tool.resultSummary)))
        if let canonical = canonicalVeilTool(server: tool.server, tool: tool.tool) {
            if canonical.hasPrefix("veil_browser_") {
                return browserLabel(canonical, argumentsSummary: tool.argumentsSummary, resultSummary: tool.resultSummary,
                                    running: running, failed: failed)
            }
            return hostLabel(canonical, running: running)
        }
        switch category(for: tool) {
        case .read:
            if let path = extractPathArgument(from: tool.argumentsSummary) ?? titleEmbeddedReadPath(tool.tool) {
                let shortPath = ActivityPathFormatter.relative(path, workspaceRoot: workspaceRoot)
                return running
                    ? VeilLabels.string("tool.read.file.running \(shortPath)")
                    : VeilLabels.string("tool.read.file \(shortPath)")
            }
            return VeilLabels.string(running ? "tool.read.running" : "tool.read")
        case .fileSearch:
            if let query = extractFileSearchArgument(from: tool.argumentsSummary, workspaceRoot: workspaceRoot) {
                return running
                    ? VeilLabels.string("tool.search.files.query.running \(query)")
                    : VeilLabels.string("tool.search.files.query \(query)")
            }
            return VeilLabels.string(running ? "tool.search.files.running" : "tool.search.files")
        case .codeSearch:
            if let query = extractCodeSearchArgument(from: tool.argumentsSummary) ?? titleEmbeddedSearchQuery(tool.tool) {
                return running
                    ? VeilLabels.string("tool.search.code.query.running \(query)")
                    : VeilLabels.string("tool.search.code.query \(query)")
            }
            return VeilLabels.string(running ? "tool.search.code.running" : "tool.search.code")
        case .webSearch:
            if let query = webSearchQuery(for: tool) {
                return running
                    ? VeilLabels.string("activity.running.search \(query)")
                    : VeilLabels.string("tool.websearch.query \(query)")
            }
            return VeilLabels.string(running ? "tool.websearch.running" : "tool.websearch")
        case .webFetch:
            let args = jsonObject(from: tool.argumentsSummary)
            let rawURL = (args?["url"] as? String) ?? (args?["Url"] as? String) ?? (args?["URL"] as? String)
                ?? firstRegexCapture(urlArgRegex, in: tool.argumentsSummary)
                ?? titleEmbeddedFetchURL(tool.tool)
            if let host = extractHost(rawURL) {
                return running
                    ? VeilLabels.string("tool.webfetch.host.running \(host)")
                    : VeilLabels.string("tool.webfetch.host \(host)")
            }
            return VeilLabels.string(running ? "tool.webfetch.running" : "tool.webfetch")
        case .builtin:
            if let kind = builtinTool(for: tool) {
                return builtinLabel(kind, running: running, workspaceRoot: workspaceRoot)
            }
            let display = externalDisplayName(tool)
            return running ? VeilLabels.string("activity.running.tool \(display)") : display
        case .browser, .host, .external:
            let display = externalDisplayName(tool)
            return running ? VeilLabels.string("activity.running.tool \(display)") : display
        }
    }

    private static func builtinLabel(_ kind: BuiltinTool, running: Bool, workspaceRoot: String?) -> String {
        switch kind {
        case .shellRead:
            return VeilLabels.string(running ? "tool.shell.read.running" : "tool.shell.read")
        case .shellWrite:
            return VeilLabels.string(running ? "tool.shell.write.running" : "tool.shell.write")
        case .shellStop:
            return VeilLabels.string(running ? "tool.shell.stop.running" : "tool.shell.stop")
        case let .mcpListTools(server):
            if let server, !server.isEmpty {
                return running
                    ? VeilLabels.string("tool.mcp.list_tools.server.running \(server)")
                    : VeilLabels.string("tool.mcp.list_tools.server \(server)")
            }
            return VeilLabels.string(running ? "tool.mcp.list_tools.running" : "tool.mcp.list_tools")
        case .toolSearch:
            return VeilLabels.string(running ? "tool.tool_search.running" : "tool.tool_search")
        case let .skill(name):
            if let name, !name.isEmpty {
                return running
                    ? VeilLabels.string("tool.skill.name.running \(name)")
                    : VeilLabels.string("tool.skill.name \(name)")
            }
            return VeilLabels.string(running ? "tool.skill.running" : "tool.skill")
        case let .imageView(path):
            if let path, !path.isEmpty {
                let shortPath = ActivityPathFormatter.relative(path, workspaceRoot: workspaceRoot)
                return running
                    ? VeilLabels.string("tool.image.view.path.running \(shortPath)")
                    : VeilLabels.string("tool.image.view.path \(shortPath)")
            }
            return VeilLabels.string(running ? "tool.image.view.running" : "tool.image.view")
        case .imageGeneration:
            return VeilLabels.string(running ? "tool.image.generate.running" : "tool.image.generate")
        case .retry:
            return VeilLabels.string(running ? "tool.retry.running" : "tool.retry")
        case .todoRead:
            return VeilLabels.string(running ? "tool.todo.read.running" : "tool.todo.read")
        case .todoWrite:
            return VeilLabels.string(running ? "tool.todo.write.running" : "tool.todo.write")
        case .planModeEnter:
            return VeilLabels.string(running ? "tool.plan.enter.running" : "tool.plan.enter")
        case .planModeExit:
            return VeilLabels.string(running ? "tool.plan.exit.running" : "tool.plan.exit")
        }
    }

    private static func browserLabel(_ name: String, argumentsSummary: String, resultSummary: String,
                                     running: Bool, failed: Bool) -> String {
        let args = jsonObject(from: argumentsSummary)
        if failed, name == "veil_browser_open" || name == "veil_browser_navigate" {
            let result = jsonObject(from: resultSummary)
            let text = (result?["content"] as? [[String: Any]])?.first?["text"] as? String
            let payload = text.flatMap { jsonObject(from: $0) } ?? result
            let error = payload?["error"] as? [String: Any]
            guard let raw = args?["url"] as? String ?? error?["url"] as? String,
                  let url = URL(string: raw), let host = url.host, !host.isEmpty else {
                return VeilLabels.string("tool.browser.act.failed")
            }
            let address = host + (url.port.map { ":\($0)" } ?? "")
            if error?["code"] as? String == "navigation_failed",
               error?["reason"] as? String == "net::ERR_CONNECTION_REFUSED" {
                return VeilLabels.string("tool.browser.connection.refused \(address)")
            }
            return VeilLabels.string("tool.browser.open.failed \(address)")
        }
        switch name {
        case "veil_browser_dev_server":
            let framework: String
            switch args?["framework"] as? String {
            case "vite": framework = "Vite"
            case "next": framework = "Next.js"
            default: return VeilLabels.string(failed ? "tool.browser.preview.failed" : (running ? "tool.browser.preview.running" : "tool.browser.preview"))
            }
            if failed { return VeilLabels.string("tool.browser.devServer.failed \(framework)") }
            return running ? VeilLabels.string("tool.browser.devServer.running \(framework)") : VeilLabels.string("tool.browser.devServer \(framework)")
        case "veil_browser_preview":
            if failed { return VeilLabels.string("tool.browser.preview.failed") }
            return VeilLabels.string(running ? "tool.browser.preview.running" : "tool.browser.preview")
        case "veil_browser_open":
            if let host = extractHost(args?["url"] as? String) {
                return running
                    ? VeilLabels.string("tool.browser.open.host.running \(host)")
                    : VeilLabels.string("tool.browser.open.host \(host)")
            }
            return VeilLabels.string(running ? "tool.browser.open.running" : "tool.browser.open")
        case "veil_browser_navigate":
            switch args?["action"] as? String {
            case "back":
                if failed { return browserGenericFailedLabel() }
                return VeilLabels.string(running ? "tool.browser.navigate.back.running" : "tool.browser.navigate.back")
            case "forward":
                if failed { return browserGenericFailedLabel() }
                return VeilLabels.string(running ? "tool.browser.navigate.forward.running" : "tool.browser.navigate.forward")
            case "reload":
                if failed { return browserGenericFailedLabel() }
                return VeilLabels.string(running ? "tool.browser.navigate.reload.running" : "tool.browser.navigate.reload")
            default:
                if let host = extractHost(args?["url"] as? String), !failed {
                    return running
                        ? VeilLabels.string("tool.browser.navigate.host.running \(host)")
                        : VeilLabels.string("tool.browser.navigate.host \(host)")
                }
                if failed { return browserGenericFailedLabel() }
                return VeilLabels.string(running ? "tool.browser.navigate.running" : "tool.browser.navigate")
            }
        case "veil_browser_snapshot":
            if failed { return VeilLabels.string("tool.browser.snapshot.failed") }
            let isDiff = (args?["diff"] as? Bool) == true
            if isDiff {
                return VeilLabels.string(running ? "tool.browser.snapshot.diff.running" : "tool.browser.snapshot.diff")
            }
            return VeilLabels.string(running ? "tool.browser.snapshot.running" : "tool.browser.snapshot")
        case "veil_browser_act":
            return browserActLabel(args: args, rawArguments: argumentsSummary, resultSummary: resultSummary,
                                   running: running, failed: failed)
        case "veil_browser_pages":
            if failed { return VeilLabels.string("tool.browser.pages.failed") }
            return VeilLabels.string(running ? "tool.browser.pages.running" : "tool.browser.pages")
        case "veil_browser_screenshot":
            if failed { return VeilLabels.string("tool.browser.screenshot.failed") }
            return VeilLabels.string(running ? "tool.browser.screenshot.running" : "tool.browser.screenshot")
        case "veil_browser_query":
            if failed { return VeilLabels.string("tool.browser.query.failed") }
            return VeilLabels.string(running ? "tool.browser.query.running" : "tool.browser.query")
        case "veil_browser_read":
            if failed { return VeilLabels.string("tool.browser.read.failed") }
            return VeilLabels.string(running ? "tool.browser.read.running" : "tool.browser.read")
        case "veil_browser_eval":
            if failed { return VeilLabels.string("tool.browser.eval.failed") }
            return VeilLabels.string(running ? "tool.browser.eval.running" : "tool.browser.eval")
        case "veil_browser_record":
            if failed { return browserGenericFailedLabel() }
            return VeilLabels.string(running ? "tool.browser.record.running" : "tool.browser.record")
        case "veil_browser_console":
            if failed { return browserGenericFailedLabel() }
            return VeilLabels.string(running ? "tool.browser.console.running" : "tool.browser.console")
        case "veil_browser_handoff":
            if failed { return browserGenericFailedLabel() }
            return VeilLabels.string(running ? "tool.browser.handoff.running" : "tool.browser.handoff")
        case "veil_browser_finish":
            if failed { return browserGenericFailedLabel() }
            return VeilLabels.string(running ? "tool.browser.finish.running" : "tool.browser.finish")
        case "veil_browser_inspect":
            if failed { return browserGenericFailedLabel() }
            return VeilLabels.string(running ? "tool.browser.inspect.running" : "tool.browser.inspect")
        case "veil_browser_viewport":
            if failed { return browserGenericFailedLabel() }
            return VeilLabels.string(running ? "tool.browser.viewport.running" : "tool.browser.viewport")
        case "veil_browser_present":
            if failed { return browserGenericFailedLabel() }
            return VeilLabels.string(running ? "tool.browser.present.running" : "tool.browser.present")
        case "veil_browser_clipboard":
            if failed { return browserGenericFailedLabel() }
            return VeilLabels.string(running ? "tool.browser.clipboard.running" : "tool.browser.clipboard")
        case "veil_browser_assets":
            if failed { return browserGenericFailedLabel() }
            return VeilLabels.string(running ? "tool.browser.assets.running" : "tool.browser.assets")
        case "veil_browser_webmcp":
            if failed { return browserGenericFailedLabel() }
            return VeilLabels.string(running ? "tool.browser.webmcp.running" : "tool.browser.webmcp")
        default:
            return running ? VeilLabels.string("activity.running.tool \(name)") : name
        }
    }

    private static func browserGenericFailedLabel() -> String {
        VeilLabels.string("tool.browser.act.failed")
    }

    private static func browserActLabel(args: [String: Any]?, rawArguments: String, resultSummary: String,
                                        running: Bool, failed: Bool) -> String {
        if failed, extractFailureCode(from: resultSummary) == "stale_snapshot" {
            return VeilLabels.string("tool.browser.act.stale")
        }
        let stepKeys = extractActStepKeys(args: args, rawArguments: rawArguments)
        guard !stepKeys.isEmpty else {
            if running { return VeilLabels.string("tool.browser.act.running") }
            return VeilLabels.string(failed ? "tool.browser.act.failed" : "tool.browser.act")
        }
        let count = stepKeys.count
        if failed, count > 1 {
            if let failedStep = extractFailedActStep(from: resultSummary), failedStep >= 0, failedStep < count {
                return VeilLabels.string("tool.browser.act.steps.failed_at \(failedStep + 1) \(count)")
            }
            return VeilLabels.string("tool.browser.act.steps.failed \(count)")
        }
        let families = Set(stepKeys.compactMap(stepFamily))
        if families.count == 1, let family = families.first {
            switch family {
            case .click:
                return VeilLabels.string(running ? "tool.browser.act.click.running" : (failed ? "tool.browser.act.click.failed" : "tool.browser.act.click"))
            case .fill:
                return VeilLabels.string(running ? "tool.browser.act.fill.running" : (failed ? "tool.browser.act.fill.failed" : "tool.browser.act.fill"))
            case .press:
                return VeilLabels.string(running ? "tool.browser.act.press.running" : (failed ? "tool.browser.act.press.failed" : "tool.browser.act.press"))
            case .scroll:
                return VeilLabels.string(running ? "tool.browser.act.scroll.running" : (failed ? "tool.browser.act.scroll.failed" : "tool.browser.act.scroll"))
            case .hover:
                return VeilLabels.string(running ? "tool.browser.act.hover.running" : (failed ? "tool.browser.act.hover.failed" : "tool.browser.act.hover"))
            case .select:
                return VeilLabels.string(running ? "tool.browser.act.select.running" : (failed ? "tool.browser.act.select.failed" : "tool.browser.act.select"))
            case .upload:
                return VeilLabels.string(running ? "tool.browser.act.upload.running" : (failed ? "tool.browser.act.upload.failed" : "tool.browser.act.upload"))
            case .dialog:
                return VeilLabels.string(running ? "tool.browser.act.dialog.running" : (failed ? "tool.browser.act.dialog.failed" : "tool.browser.act.dialog"))
            case .wait:
                return VeilLabels.string(running ? "tool.browser.act.wait.running" : (failed ? "tool.browser.act.wait.failed" : "tool.browser.act.wait"))
            case .download:
                return VeilLabels.string(running ? "tool.browser.act.download.running" : (failed ? "tool.browser.act.download.failed" : "tool.browser.act.download"))
            case .pointer:
                return VeilLabels.string(running ? "tool.browser.act.pointer.running" : (failed ? "tool.browser.act.pointer.failed" : "tool.browser.act.pointer"))
            }
        }
        if count > 1 {
            return running
                ? VeilLabels.string("tool.browser.act.steps.running \(count)")
                : VeilLabels.string("tool.browser.act.steps \(count)")
        }
        return VeilLabels.string(running ? "tool.browser.act.running" : (failed ? "tool.browser.act.failed" : "tool.browser.act"))
    }

    private static func hostLabel(_ name: String, running: Bool) -> String {
        switch name {
        case "veil_thread_read":
            return VeilLabels.string(running ? "tool.host.thread_read.running" : "tool.host.thread_read")
        case "veil_wait_start":
            return VeilLabels.string(running ? "tool.host.wait_start.running" : "tool.host.wait_start")
        case "veil_wait_list":
            return VeilLabels.string(running ? "tool.host.wait_list.running" : "tool.host.wait_list")
        case "veil_wait_cancel":
            return VeilLabels.string(running ? "tool.host.wait_cancel.running" : "tool.host.wait_cancel")
        case "veil_wait_transfer":
            return VeilLabels.string(running ? "tool.host.wait_transfer.running" : "tool.host.wait_transfer")
        case "veil_window_run":
            return VeilLabels.string(running ? "tool.host.window_run.running" : "tool.host.window_run")
        case "veil_share":
            return VeilLabels.string(running ? "tool.host.share.running" : "tool.host.share")
        case "veil_share_show":
            return VeilLabels.string(running ? "tool.host.share_show.running" : "tool.host.share_show")
        case "veil_work_create":
            return VeilLabels.string(running ? "tool.host.task_create.running" : "tool.host.task_create")
        case "veil_work_list":
            return VeilLabels.string(running ? "tool.host.task_list.running" : "tool.host.task_list")
        case "veil_work_update":
            return VeilLabels.string(running ? "tool.host.task_update.running" : "tool.host.task_update")
        case "veil_work_slots":
            return VeilLabels.string(running ? "tool.host.task_slots.running" : "tool.host.task_slots")
        case "veil_secret_exec":
            return VeilLabels.string(running ? "tool.host.secret_exec.running" : "tool.host.secret_exec")
        case "veil_device_logs":
            return VeilLabels.string(running ? "tool.host.device_logs.running" : "tool.host.device_logs")
        case "veil_schedule_create":
            return VeilLabels.string(running ? "tool.host.schedule_create.running" : "tool.host.schedule_create")
        case "veil_schedule_list":
            return VeilLabels.string(running ? "tool.host.schedule_list.running" : "tool.host.schedule_list")
        case "veil_schedule_update":
            return VeilLabels.string(running ? "tool.host.schedule_update.running" : "tool.host.schedule_update")
        case "veil_schedule_delete":
            return VeilLabels.string(running ? "tool.host.schedule_delete.running" : "tool.host.schedule_delete")
        default:
            return running ? VeilLabels.string("activity.running.tool \(name)") : name
        }
    }
}

/// Expandable details for a single `.toolCall` entry in `ActivityEntryView`.
struct ToolCallDetailView: View {
    let item: VPItem
    var workspaceRoot: String? = nil
    @Environment(\.veilMarkdownMedia) private var media

    private var argumentsText: String { ToolCallPresentation.formattedPayload(item.toolCall.argumentsSummary) }
    private var resultText: String { ToolCallPresentation.formattedPayload(item.toolCall.resultSummary) }
    private var rawID: String { ToolCallPresentation.rawIdentifier(item.toolCall) }
    private var showRawID: Bool {
        ToolCallPresentation.category(for: item.toolCall) != .external
            || rawID != ToolCallPresentation.externalDisplayName(item.toolCall)
    }

    var body: some View {
        let tool = item.toolCall
        if let media, let url = ToolCallPresentation.viewedImageURL(for: item, context: media) {
            VStack(alignment: .leading, spacing: 6) {
                LocalMediaCard(viewedImage: url, context: media).id(url)
                DisclosureGroup {
                    payload
                } label: {
                    Text("markdown.details", bundle: .module)
                }
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
            }
        } else if item.status == .completed, !item.isEffectivelyFailed, !tool.resultSummary.isEmpty,
           let path = ToolCallPresentation.readFilePath(for: tool) {
            let relative = ActivityPathFormatter.relative(path, workspaceRoot: workspaceRoot)
            let source = ToolCallPresentation.readSource(for: tool)
            VStack(alignment: .leading, spacing: 6) {
                if ToolCallPresentation.readIsCountOnly(tool) {
                    Text(verbatim: source)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                } else {
                    CodeBlockView(file: relative, source: source)
                }
                if !argumentsText.isEmpty {
                    DisclosureGroup {
                        payloadText(argumentsText, color: VeilTheme.secondaryText)
                    } label: {
                        Text("item.tool.arguments", bundle: .module)
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                }
            }
        } else {
            payload
        }
    }

    private var stepSummaries: [String] {
        guard ToolCallPresentation.canonicalVeilTool(server: item.toolCall.server, tool: item.toolCall.tool) == "veil_browser_act" else { return [] }
        return ToolCallPresentation.actStepSummaries(argumentsSummary: item.toolCall.argumentsSummary)
    }

    private var failedStepIndex: Int? {
        guard item.isEffectivelyFailed, !stepSummaries.isEmpty,
              let index = ToolCallPresentation.extractFailedActStep(from: item.toolCall.resultSummary),
              stepSummaries.indices.contains(index) else { return nil }
        return index
    }

    private var payload: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showRawID, !rawID.isEmpty {
                Text(verbatim: rawID)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .textSelection(.enabled)
            }
            if !stepSummaries.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(stepSummaries.enumerated()), id: \.offset) { index, summary in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: "\(index + 1).")
                                .foregroundStyle(VeilTheme.tertiaryText)
                                .frame(minWidth: 14, alignment: .trailing)
                            Text(verbatim: summary)
                                .foregroundStyle(index == failedStepIndex ? VeilTheme.danger : VeilTheme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(size: 12))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !argumentsText.isEmpty {
                    DisclosureGroup {
                        payloadText(argumentsText, color: VeilTheme.secondaryText)
                    } label: {
                        Text("item.tool.arguments", bundle: .module)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(VeilTheme.tertiaryText)
                }
            }
            Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 6) {
                if stepSummaries.isEmpty, !argumentsText.isEmpty {
                    GridRow {
                        Text("item.tool.arguments", bundle: .module)
                            .fixedSize()
                            .foregroundStyle(VeilTheme.tertiaryText)
                        payloadText(argumentsText, color: VeilTheme.secondaryText)
                    }
                }
                if !resultText.isEmpty {
                    GridRow {
                        Text(item.isEffectivelyFailed ? "item.tool.error" : "item.tool.result", bundle: .module)
                            .fixedSize()
                            .foregroundStyle(item.isEffectivelyFailed ? VeilTheme.danger : VeilTheme.tertiaryText)
                        resultContent
                    }
                }
            }
            .font(.system(size: 11, weight: .medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var resultContent: some View {
        let parts = ToolCallPresentation.splitResultPayload(item.toolCall.resultSummary)
        return VStack(alignment: .leading, spacing: 6) {
            if item.isEffectivelyFailed, let code = ToolCallPresentation.extractFailureCode(from: item.toolCall.resultSummary) {
                Text(verbatim: code)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(VeilTheme.danger)
                    .textSelection(.enabled)
            }
            if !parts.formatted.isEmpty {
                payloadText(parts.formatted, color: VeilTheme.secondaryText)
            }
            if !parts.note.isEmpty {
                Text(verbatim: parts.note)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func payloadText(_ text: String, color: Color) -> some View {
        let lineCount = text.reduce(into: 1) { count, char in if char == "\n" { count += 1 } }
        let content = Text(verbatim: text)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(color)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        if lineCount > 10 || text.count > 500 {
            ScrollView { content }
                .frame(height: 180)
        } else {
            content
        }
    }
}
