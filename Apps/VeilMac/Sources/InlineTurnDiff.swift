import SwiftUI
import VeilProtocol
import VeilUI

/// A file event only carries counts. Read the same turn snapshot as the review
/// panel, never the current file contents or another turn's working tree.
struct InlineTurnDiff: View {
    @Environment(HostStore.self) private var host
    let threadID: String
    let turnID: String
    let path: String
    let turnActive: Bool
    let openReview: () -> Void

    @State private var rows: [DiffRow]?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let rows {
                if rows.isEmpty {
                    HStack {
                        Text("result.file.unavailable").foregroundStyle(.secondary)
                        Spacer()
                        Button("result.file.sidebar", action: openReview).buttonStyle(.link)
                    }
                    .font(.callout)
                    .padding(10)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(rows) { row in
                                DiffRowView(row, toggle: { _ in }, load: { _ in openReview() })
                            }
                        }
                        .textSelection(.enabled)
                    }
                    .frame(height: min(280, CGFloat(rows.count) * 21 + 6))
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(10)
            }
        }
        .background(VeilTheme.codeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VeilTheme.separator))
        .task(id: turnActive) {
            let result = try? await host.readDiff(.with {
                $0.threadID = threadID
                $0.turnID = turnID
                $0.source = .turn
                $0.path = path
            })
            guard !Task.isCancelled else { return }
            guard let file = result?.files.first(where: { $0.path == path }), !file.bodyOmitted else {
                rows = []
                return
            }
            // The clickable file row already supplies the header.
            rows = Array(DiffRows.rows([file], layout: .unified, collapsed: []).dropFirst())
        }
    }
}
