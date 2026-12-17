import AppKit
import SwiftUI
import VeilUI

struct DocumentReader: View {
    let kind: FileReaderKind
    let source: String
    let path: String
    let workspace: String
    let open: (MarkdownFileReference) -> Void
    @State private var table: PreviewTable?
    @State private var json: PreviewNode?
    @State private var headings: [Int: String] = [:]
    @State private var blocks: [MarkdownBlock] = []
    @State private var failed = false

    var body: some View {
        Group {
            if failed {
                ContentUnavailableView("inspector.files.unavailable.title", systemImage: "doc.badge.ellipsis",
                                       description: Text("reader.sourceHint"))
            } else if kind == .html {
                RestrictedWebPreview(source: source)
            } else if kind == .mermaid || kind == .math {
                ScrollView { DiagramBlock(language: kind == .math ? "math" : "mermaid", code: source).padding() }
            } else if kind == .markdown {
                markdown
            } else if let table {
                TablePreview(table: table)
            } else if let json {
                List {
                    OutlineGroup(json.children?.isEmpty == false ? json.children! : [json], children: \.children) { node in
                        HStack(spacing: 10) {
                            Text(verbatim: node.label)
                            Spacer(minLength: 4)
                            Text(verbatim: node.value).foregroundStyle(node.children == nil ? VeilTheme.accent : VeilTheme.primaryText)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 5)
                        .font(.system(size: 12.5, design: .monospaced))
                        .contextMenu {
                            Button("inspector.files.copy_path") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(node.path, forType: .string)
                            }
                        }
                    }
                }
                .listStyle(.plain)
            } else { ProgressView() }
        }
        .task {
            let result = await Task.detached(priority: .userInitiated) { [source, kind] in
                switch kind {
                case .csv, .tsv: return Parsed.table(PreviewTable(source: source, separator: kind == .csv ? "," : "\t"))
                case .json, .jsonLines: return Parsed.json(try? PreviewNode(json: source, lines: kind == .jsonLines))
                case .markdown: return Parsed.markdown(MarkdownParser.blocks(source))
                default: return Parsed.other
                }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .table(let t): table = t; failed = t == nil
            case .json(let j): json = j; failed = j == nil
            case .markdown(let parsed):
                blocks = parsed
                for (index, block) in parsed.enumerated() {
                    if case let .heading(level, title) = block, level <= 3 { headings[index] = title }
                }
            case .other: break
            }
        }
    }

    private enum Parsed: Sendable {
        case table(PreviewTable?), json(PreviewNode?), markdown([MarkdownBlock]), other
    }

    private var markdown: some View {
        let base = URL(fileURLWithPath: workspace, isDirectory: true).appendingPathComponent(path).deletingLastPathComponent()
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if headings.count > 1 {
                    HStack {
                        Menu {
                            ForEach(headings.keys.sorted(), id: \.self) { i in
                                Button(headings[i] ?? "") { proxy.scrollTo(i, anchor: .top) }
                            }
                        } label: { Label("reader.outline", systemImage: "list.bullet.indent") }
                        .fixedSize()
                        Spacer()
                    }.padding(.horizontal).padding(.vertical, 8)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 13) {
                        ForEach(blocks.indices, id: \.self) { i in
                            MarkdownBlockView(block: blocks[i], fontSize: 14, muted: false)
                                .padding(.top, headings[i] == nil ? 0 : 6).id(i)
                        }
                    }.padding(20)
                }
                .environment(\.veilMarkdownMedia, workspace.isEmpty ? nil : MarkdownMediaContext(workspaceRoot: base.path))
                .environment(\.veilOpenFileLink, MarkdownFileLinkAction(id: base) { ref in
                    guard !workspace.isEmpty else { return }
                    let target = URL(fileURLWithPath: ref.path, relativeTo: base).standardizedFileURL.path
                    let prefix = URL(fileURLWithPath: workspace).standardizedFileURL.path + "/"
                    guard target.hasPrefix(prefix) else { return }
                    open(.init(path: String(target.dropFirst(prefix.count)), line: ref.line, endLine: ref.endLine))
                })
            }
        }
    }
}

struct TablePreview: View {
    let table: PreviewTable
    var body: some View {
        VStack(spacing: 0) {
            DataGrid(table: table)
            if table.truncated { Text("reader.limited").font(.caption).padding(6) }
        }
    }
}

/// NSTableView virtualizes the visible cells and keeps the column header fixed.
private struct DataGrid: NSViewRepresentable {
    let table: PreviewTable
    func makeCoordinator() -> Coordinator { Coordinator(table) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let grid = NSTableView()
        grid.style = .fullWidth
        grid.usesAlternatingRowBackgroundColors = true
        grid.allowsColumnReordering = false
        grid.rowHeight = 26
        grid.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        grid.allowsMultipleSelection = true
        for (i, title) in table.columns.enumerated() {
            let column = NSTableColumn(identifier: .init(String(i)))
            column.title = title.isEmpty ? "#\(i + 1)" : title
            let samples = [column.title] + table.rows.prefix(50).compactMap { $0.indices.contains(i) ? $0[i] : nil }
            let width = samples.map { (String($0.prefix(60)) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width }.max() ?? 0
            column.minWidth = min(120, max(56, width + 16))
            column.width = min(280, max(72, width + 25))
            column.sortDescriptorPrototype = NSSortDescriptor(key: String(i), ascending: true)
            grid.addTableColumn(column)
        }
        grid.delegate = context.coordinator
        grid.dataSource = context.coordinator
        scroll.documentView = grid
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {}

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var rows: [[String]]
        init(_ table: PreviewTable) { rows = table.rows }
        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, let i = Int(column.identifier.rawValue) else { return nil }
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NSTextField ?? NSTextField(labelWithString: "")
            cell.identifier = column.identifier
            cell.stringValue = rows[row].indices.contains(i) ? rows[row][i] : ""
            cell.toolTip = cell.stringValue
            cell.isSelectable = true
            cell.lineBreakMode = .byTruncatingTail
            cell.alignment = Double(cell.stringValue) == nil ? .left : .right
            cell.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
            return cell
        }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            guard let sort = tableView.sortDescriptors.first, let key = sort.key, let i = Int(key) else { return }
            let numeric = rows.allSatisfy { $0.indices.contains(i) && Double($0[i])?.isFinite == true }
            rows.sort {
                let a = $0.indices.contains(i) ? $0[i] : ""
                let b = $1.indices.contains(i) ? $1[i] : ""
                if numeric, let x = Double(a), let y = Double(b) { return sort.ascending ? x < y : x > y }
                return a.localizedStandardCompare(b) == (sort.ascending ? .orderedAscending : .orderedDescending)
            }
            tableView.reloadData()
        }
    }
}
