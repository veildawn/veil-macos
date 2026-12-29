import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct DocumentReader: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let threadID: String
    let kind: FileReaderKind
    let source: String
    var bytes = Data()
    let path: String
    let open: (MarkdownFileReference) -> Void
    @State private var table: PreviewTable?
    @State private var tree: PreviewNode?
    @State private var document: MarkdownDocument?
    @State private var failed = false

    var body: some View {
        Group {
            if failed {
                ContentUnavailableView("inspector.files.unavailable.title", systemImage: "doc.badge.ellipsis",
                                       description: bytes.isEmpty ? Text("reader.sourceHint") : nil)
            } else if kind == .html {
                RestrictedWebPreview(source: source)
            } else if kind == .mermaid || kind == .math {
                ScrollView { DiagramBlock(language: kind == .math ? "math" : "mermaid", code: source).padding() }
            } else if let document {
                MarkdownDocumentView(document: document, path: path, outlineLabel: String(localized: "reader.outline"),
                                     openFile: open, openWeb: openWeb, loadImage: loadImage)
            } else if let table {
                TablePreview(table: table)
            } else if let tree {
                FileDataOutline(node: tree)
            } else { ProgressView() }
        }
        .task {
            let result = await Task.detached(priority: .userInitiated) { [source, bytes, kind] in
                switch kind {
                case .csv, .tsv: return Parsed.table(PreviewTable(source: source, separator: kind == .csv ? "," : "\t"))
                case .json, .jsonLines: return Parsed.tree(try? PreviewNode(json: source, lines: kind == .jsonLines))
                case .jsonComments: return Parsed.tree(try? PreviewNode(json: source, allowingComments: true))
                case .propertyList: return Parsed.tree(try? PreviewNode(propertyList: bytes.isEmpty ? Data(source.utf8) : bytes))
                case .markdown: return Parsed.markdown(MarkdownDocument(source))
                case .html, .mermaid, .math, .pdf, .media, .office, .archive, .database: return Parsed.other
                }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .table(let t): table = t; failed = t == nil
            case .tree(let parsed): tree = parsed; failed = parsed == nil
            case .markdown(let parsed): document = parsed
            case .other: break
            }
        }
    }

    private enum Parsed: Sendable {
        case table(PreviewTable?), tree(PreviewNode?), markdown(MarkdownDocument), other
    }

    private func openWeb(_ url: URL) {
        if BrowserPreferences.shouldOpenInBuiltInBrowser(url) {
            window.openBrowserURL(url.absoluteString, for: threadID)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    private func loadImage(_ path: String) async -> NSImage? {
        // The host authorizes this path before we see any bytes. Do not read
        // the local path from the UI or decode SVG/executable document formats.
        let result: VPFileReadResponse? = try? await host.request(.fileRead, VPFileReadRequest.with {
            $0.threadID = threadID
            $0.path = path
            $0.allowExternal = self.path.hasPrefix("/")
            $0.maxBytes = 8 * 1024 * 1024
        })
        guard !Task.isCancelled, let result, !result.tooLarge, result.isBinary,
              result.isImageFile, !result.isSVGImage else { return nil }
        return DecodedFileImage.decode(from: result)?.image
    }
}

/// Shared key/value outline for JSON variants and Apple property lists.
struct FileDataOutline: View {
    let node: PreviewNode

    var body: some View {
        let roots = node.children.flatMap { $0.isEmpty ? nil : $0 } ?? [node]
        List {
            OutlineGroup(roots, children: \.children) { node in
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
