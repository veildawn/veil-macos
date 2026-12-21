// Standalone fixtures. No application model, Host or network connection.
import AppKit
import SwiftUI
import VeilUI
import VeilProtocol

struct Sample: Identifiable {
    let id: String
    let sent: Bool
    let text: String
    init(_ id: String, _ sent: Bool, _ text: String) {
        self.id = id
        self.sent = sent
        self.text = text
    }
}

struct Preview: View {
    var startAtBottom = false
    var reading = false
    let member = MessageAuthor(name: "林知夏", glyph: "v1.cat.glance.0", color: "#548FE1")
    @State var rows = [
        Sample("1", true, "周六去苏州，想慢慢走一圈。"),
        Sample("2", true, "帮我排个半日路线，最好能留点时间喝茶。"),
        Sample("3", false, "好，上午从北寺塔出发。"),
        Sample("4", false, "先去**拙政园**看晨光，再沿着平江路往南走。中间留一小时坐下来喝茶，不用赶着打卡。"),
        Sample("5", false, """
        | 时间 | 地点 | 行程建议 |
        | --- | --- | --- |
        | 08:30 | 拙政园 | 先看远香堂，再沿水边走到小飞虹。 |
        | 10:00 | 平江路 | 走河边的小巷，路过石桥可以停下来拍照。 |
        | 11:00 | 茶馆 | 找个临窗的位置，试试碧螺春。 |
        """),
        Sample("6", true, "把路线写成一行 Swift 数组吧。"),
        Sample("7", false, "```swift\nlet stops = [\"拙政园\", \"平江路\", \"茶馆\"]\n```")
    ]
    @State var draft = ""
    @FocusState private var focused: Bool
    @State private var follow = AutoScrollBox(following: false)
    @State private var positions = TimelineRowPositions()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let start: Int64 = 1_800_000_000_000
        let groups = ChatGrouping.groups(rows.enumerated().map {
            ($0.element.id, $0.element.sent ? .user : .member("demo"), start + Int64($0.offset) * 30_000, false)
        })
        GeometryReader { geometry in
            let inset = WorkspaceColumns.conversationInset(for: geometry.size.width)
            VStack(spacing: 0) {
                HStack(spacing: 7) {
                    MemberAvatarView(member, size: 22)
                    Text(verbatim: member.name).font(.system(size: 13, weight: .medium))
                    Text("模拟对话 · 旅行规划").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                    Spacer()
                    Image(systemName: "magnifyingglass").frame(width: 28)
                    Image(systemName: "sidebar.right").frame(width: 28)
                }.frame(height: 44).padding(.horizontal, 16)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ChatDateDivider(label: "今天", isDay: true)
                            ForEach(rows) { row in
                                message(row, group: groups[row.id] ?? .init())
                                    .padding(.vertical, 3)
                            }
                            Color.clear.frame(height: 6).id("bottom")
                        }
                        .frame(maxWidth: VeilTheme.Metrics.conversationMaxWidth)
                        .padding(.horizontal, inset).padding(.top, 20)
                        .frame(maxWidth: .infinity)
                        .veilTimelineScroller { _ in } onLiveScroll: { event in
                            follow.tracker.handleLiveScroll(event, now: ProcessInfo.processInfo.systemUptime)
                                .perform(proxy: proxy, bottomID: "bottom", reduceMotion: reduceMotion)
                        }
                        .trackTimelineDocument(positions) { metrics in
                            follow.handleMetrics(metrics, observesScrollPhases: true)
                                .perform(proxy: proxy, bottomID: "bottom", reduceMotion: reduceMotion)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        TimelineJumpButton(follow: follow, title: Text("滚动到底部")) {
                            jump(proxy, animated: true)
                        }
                        .padding(.bottom, 12)
                    }
                    .onAppear { if startAtBottom || interactive { jump(proxy, animated: false) } }
                    .task {
                        guard reading else { return }
                        try? await Task.sleep(for: .milliseconds(200))
                        follow.pauseFollowing()
                        proxy.scrollTo("1", anchor: .top)
                    }
                    .onChange(of: rows.count) { jump(proxy, animated: false) }
                    composer.padding(.horizontal, inset).padding(.bottom, 20)
                }
            }
        }
        .background(VeilTheme.background)
    }

    private func jump(_ proxy: ScrollViewProxy, animated: Bool) {
        follow.requestScrollToBottom(animated: animated)
            .perform(proxy: proxy, bottomID: "bottom", reduceMotion: reduceMotion)
    }

    private func message(_ row: Sample, group: ChatGrouping) -> some View {
        let item = VPItem.with {
            $0.id = row.id
            $0.turnID = row.id
            $0.text = row.text
            $0.status = .completed
            $0.kind = row.sent ? .userMessage : .assistantMessage
        }
        return VStack(alignment: .leading, spacing: 6) {
            if !row.sent && !group.continues { MessageAuthorView(member) }
            TimelineRowView(row.sent ? .user(item) : .assistant(item), turnActive: false,
                            assistantMeta: { _ in AssistantMessageMeta(modelLabel: "示例") },
                            onQuote: { draft = "> " + $0.text + "\n\n" })
        }
    }

    private var composer: some View {
        VStack(spacing: 8) {
            TextField("给林知夏发消息", text: $draft, axis: .vertical).textFieldStyle(.plain)
                .font(.system(size: 14)).lineLimit(1...5).frame(minHeight: 59, alignment: .topLeading)
                .focused($focused)
            ComposerToolbar {
                Image(systemName: "plus").frame(width: 24)
                Button { draft += "🙂" } label: { Image(systemName: "face.smiling").frame(width: 24) }
            } status: {
                Text("3%").font(.caption)
                Label("派发任务", systemImage: "checklist").composerOptionLabel()
            } picker: {
                EmptyView()
            } send: {
                Button {
                    rows.append(Sample(UUID().uuidString, true, draft))
                    draft = ""
                } label: {
                    Image(systemName: "arrow.up").foregroundStyle(.white).frame(width: 28, height: 28)
                        .background(draft.isEmpty ? VeilTheme.tertiaryText : VeilTheme.accent, in: Circle())
                }.disabled(draft.isEmpty)
            }.buttonStyle(.plain).foregroundStyle(VeilTheme.composerSecondaryText)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(ComposerSurface(focused: focused))
        .frame(maxWidth: VeilTheme.Metrics.conversationMaxWidth)
    }
}

let app = NSApplication.shared
VeilScrollbars.install()
let interactive = CommandLine.arguments.contains("--interactive")
app.setActivationPolicy(interactive ? .regular : .prohibited)
let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 800, height: 850),
                      styleMask: interactive ? [.titled, .closable, .resizable] : [.borderless], backing: .buffered, defer: false)
window.title = "Veil · 模拟聊天（仅内存）"
window.isReleasedWhenClosed = false
if interactive {
    window.contentView = NSHostingView(rootView: Preview())
    window.contentMinSize = NSSize(width: 350, height: 400)
    window.center()
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    _ = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
        MainActor.assumeIsolated { NSApp.terminate(nil) }
    }
    app.run()
} else {
    for (name, width, height, dark) in [("light", 840, 970, false), ("reading", 580, 560, false), ("dark", 390, 970, true), ("narrow", 365, 583, false)] {
        let host = NSHostingView(rootView: Preview(startAtBottom: name == "narrow", reading: name == "reading").environment(\.locale, Locale(identifier: "zh-Hans")).environment(\.colorScheme, dark ? .dark : .light))
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setContentSize(NSSize(width: width, height: height))
        window.orderBack(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.55))
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to:
            URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name + ".png"))
    }
    window.orderOut(nil)
}
