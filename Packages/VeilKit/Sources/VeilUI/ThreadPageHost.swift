import SwiftUI

@MainActor public enum ConversationMemory {
    static let releaseHiddenPages = Notification.Name("Veil.releaseHiddenThreadPages")

    public static func releaseCaches() async {
        NotificationCenter.default.post(name: releaseHiddenPages, object: nil)
        MarkdownRenderingCache.shared.clear()
        MarkdownTextPool.clear()
        MediaThumbnail.clearCache()
        await MarkdownRenderWorker.shared.clear()
    }
}

private struct ThreadPageActiveKey: EnvironmentKey {
    static let defaultValue = true
}

public extension EnvironmentValues {
    var isThreadPageActive: Bool {
        get { self[ThreadPageActiveKey.self] }
        set { self[ThreadPageActiveKey.self] = newValue }
    }
}

/// Keep recent conversation trees mounted so streaming layout, scroll views
/// and inspector tabs have a stable identity even while another page is frontmost.
public struct ThreadPageHost<Content: View>: View {
    private let selection: String?
    private let retain: (String) -> Bool
    private let page: (String) -> Content
    // Remember the order for the next selection without rendering the
    // current set of pages twice. An eviction replaces the history.
    // Xcode 26 can specialize the public initializer in the app target,
    // which needs to link the metadata for this @State value from VeilUI.
    @usableFromInline final class History {
        var ids: [String] = []
    }

    private struct PageSet: Equatable {
        let history: ObjectIdentifier
        let ids: [String]
    }

    @State private var recent = History()

    /// A nil selection parks the existing pages without opening a new one.
    public init(selection: String?, retain: @escaping (String) -> Bool,
                @ViewBuilder page: @escaping (String) -> Content) {
        self.selection = selection
        self.retain = retain
        self.page = page
    }

    public var body: some View {
        // A full Markdown document is heavier than its store. Fall back to
        // the saved reading anchor beyond the four most recent pages per pane.
        let selected = selection.map { [$0] } ?? []
        let ids = selected + recent.ids.filter { $0 != selection && retain($0) }.prefix(4 - selected.count)
        ZStack {
            // Switching between mounted pages changes visibility, not sibling order.
            ForEach(ids.sorted(), id: \.self) { id in
                let active = id == selection
                page(id)
                    .modifier(RetainedPageWidth(active: active))
                    .environment(\.isThreadPageActive, active)
                    // Apply opacity once to the page. Propagating it through every
                    // message and embedded AppKit view is costly on each switch.
                    .compositingGroup()
                    .opacity(active ? 1 : 0)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
                    .zIndex(active ? 1 : 0)
            }
        }
        // Pressure can coincide with navigation. Seed the new history from
        // the next render, even when the sole visible ID stays the same.
        .onChange(of: PageSet(history: ObjectIdentifier(recent), ids: ids), initial: true) { [recent] in
            recent.ids = ids
        }
        .onReceive(NotificationCenter.default.publisher(for: ConversationMemory.releaseHiddenPages)) { _ in
            recent = History()
        }
        .task(id: selection) {
            guard ids.count > selected.count else { return }
            // Preserve short round trips. Drop older view trees even if the
            // user stays in a single conversation for the rest of the day.
            do { try await Task.sleep(for: .seconds(selection == nil ? 30 : 90)) } catch { return }
            if !Task.isCancelled { recent = History() }
        }
    }
}

/// Keep streaming into retained pages at their last visible width. Only the
/// front page should rewrap Markdown when a sidebar or window changes width.
private struct RetainedPageWidth: ViewModifier {
    let active: Bool
    @State private var retainedWidth: CGFloat?

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            content
                .frame(width: active ? geometry.size.width : retainedWidth ?? geometry.size.width,
                       height: geometry.size.height)
                // Capture while visible. The sidebar can disappear in the same
                // update that hides this page, changing the proposed width.
                .onChange(of: active ? geometry.size.width : nil, initial: true) { _, width in
                    if let width { retainedWidth = width }
                }
        }
    }
}

/// Keep a pane at its last visible width on short round trips. A hidden
/// pane takes no layout space and never mounts until its first visit.
public struct RetainedPane<Content: View>: View {
    private let width: CGFloat?
    private let content: () -> Content
    @State private var lastWidth: CGFloat?

    public init(width: CGFloat?, @ViewBuilder content: @escaping () -> Content) {
        self.width = width
        self.content = content
    }

    public var body: some View {
        if let retainedWidth = width ?? lastWidth {
            content()
                .frame(width: retainedWidth)
                .disabled(width == nil)
                .allowsHitTesting(width != nil)
                .accessibilityHidden(width == nil)
                .frame(width: width ?? 0, alignment: .leading)
                .clipped()
                .onChange(of: width, initial: true) { _, width in
                    if let width { lastWidth = width }
                }
                .releaseAfterInactivity(width == nil) { lastWidth = nil }
        }
    }
}

private extension View {
    // Returning to the pane cancels the pending release.
    func releaseAfterInactivity(_ hidden: Bool, release: @escaping @MainActor () -> Void) -> some View {
        task(id: hidden) {
            guard hidden else { return }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            if !Task.isCancelled { release() }
        }
    }
}
