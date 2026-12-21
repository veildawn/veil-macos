import SwiftUI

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
    private let selection: String
    private let retain: (String) -> Bool
    private let page: (String) -> Content
    @State private var recent: [String] = []

    public init(selection: String, retain: @escaping (String) -> Bool,
                @ViewBuilder page: @escaping (String) -> Content) {
        self.selection = selection
        self.retain = retain
        self.page = page
    }

    public var body: some View {
        // A full Markdown document is heavier than its store. Fall back to
        // the saved reading anchor beyond the four most recent pages per pane.
        let ids = [selection] + recent.filter { $0 != selection && retain($0) }.prefix(3)
        ZStack {
            ForEach(ids, id: \.self) { id in
                let active = id == selection
                page(id)
                    .modifier(RetainedPageWidth(active: active))
                    .environment(\.isThreadPageActive, active)
                    .opacity(active ? 1 : 0)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
                    .zIndex(active ? 1 : 0)
            }
        }
        .onChange(of: ids, initial: true) { recent = ids }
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
                .onChange(of: active) {
                    if !active { retainedWidth = geometry.size.width }
                }
        }
    }
}
