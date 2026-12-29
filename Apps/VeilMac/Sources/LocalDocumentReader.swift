import AVKit
import PDFKit
import Quartz
import SQLite3
import SwiftUI
import VeilUI

/// Host has accepted the path. Recheck containment before handing a local URL
/// to system readers, including on reload after a symlink replacement.
struct LocalDocumentReader: View {
    let kind: FileReaderKind
    let workspace: String
    let path: String
    let hostPath: String
    @State private var url: URL?
    @State private var failed = false
    @State private var tables: [String] = []
    @State private var selected = ""
    @State private var table: PreviewTable?
    @State private var archive: [ArchiveEntry] = []

    var body: some View {
        VStack(spacing: 0) {
            if failed {
                ContentUnavailableView("inspector.files.unavailable.title", systemImage: "doc.badge.ellipsis")
            } else if let url {
                switch kind {
                case .pdf: PDFReader(url: url)
                case .media: PlayerReader(url: url)
                case .archive:
                    List(archive, children: \.children) { item in
                        Label(item.name, systemImage: item.children == nil ? "doc" : "folder")
                    }.listStyle(.inset)
                case .database:
                    Picker("reader.table", selection: $selected) {
                        ForEach(tables, id: \.self) { Text(verbatim: $0).tag($0) }
                    }.padding(10)
                    if let table { TablePreview(table: table).id(selected) }
                    else { ProgressView() }
                default: SystemPreview(url: url)
                }
            } else { ProgressView() }
        }
        .task {
            guard let target = MarkdownFileLinks.localFile(path: path, workspace: workspace, hostPath: hostPath) else {
                failed = true
                return
            }
            if kind == .database {
                tables = await Task.detached { DatabaseReader.read(target, table: nil)?.rows.compactMap(\.first) ?? [] }.value
                guard let first = tables.first else { failed = true; return }
                selected = first
            } else if kind == .archive {
                archive = await Task.detached { ArchiveEntry.list(target) }.value
                guard !archive.isEmpty else { failed = true; return }
            }
            url = target
        }
        .task(id: selected) {
            guard let url, kind == .database else { return }
            table = nil
            let result = await Task.detached { [selected] in DatabaseReader.read(url, table: selected) }.value
            guard !Task.isCancelled else { return }
            table = result
            failed = result == nil
        }
    }
}

private struct SystemPreview: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.previewItem = url as NSURL
        return view
    }
    func updateNSView(_ view: QLPreviewView, context: Context) {}
    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}

private struct PlayerReader: View {
    let url: URL
    @State private var player: AVPlayer?
    @State private var fallback = false
    @State private var audio = false
    @State private var videoSize = CGSize.zero
    @State private var duration = 0.0
    @State private var preview: URL?

    var body: some View {
        Group {
            if fallback {
                Button { preview = url } label: {
                    Label("inspector.files.quick_look", systemImage: "eye")
                }
            } else if audio {
                AudioFilePreview(url: url)
            } else if player != nil {
                MediaMovie(url: url, videoSize: videoSize, duration: duration, player: $player) {
                    preview = url
                }
                .clipShape(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius))
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { ProgressView() }
        }
        .veilQuickLookPreview($preview)
        .task {
            let asset = AVURLAsset(url: url)
            guard (try? await asset.load(.isPlayable)) == true else { fallback = true; return }
            guard let tracks = try? await asset.loadTracks(withMediaType: .video) else { fallback = true; return }
            guard let track = tracks.first else { audio = true; return }
            guard let (size, transform) = try? await track.load(.naturalSize, .preferredTransform),
                  let seconds = try? await asset.load(.duration).seconds,
                  seconds.isFinite, seconds > 0 else { fallback = true; return }
            let display = size.applying(transform)
            guard display.width.isFinite, display.height.isFinite, display.width != 0, display.height != 0 else {
                fallback = true
                return
            }
            guard !Task.isCancelled else { return }
            videoSize = CGSize(width: abs(display.width), height: abs(display.height))
            duration = seconds
            player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        }
        .onDisappear { player?.pause() }
    }
}

struct PDFReader: View {
    let url: URL
    @State private var pdf = PDFView()
    @State private var query = ""
    @State private var page = 1
    @State private var total = 0
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { pdf.goToPreviousPage(nil) } label: { Image(systemName: "chevron.left") }.disabled(page <= 1)
                    .accessibilityLabel(Text("reader.pdf.previous")).help(Text("reader.pdf.previous"))
                Text(verbatim: "\(page) / \(total)").monospacedDigit()
                Button { pdf.goToNextPage(nil) } label: { Image(systemName: "chevron.right") }.disabled(page >= total)
                    .accessibilityLabel(Text("reader.pdf.next")).help(Text("reader.pdf.next"))
                TextField("reader.pdf.search", text: $query).onSubmit {
                    guard !query.isEmpty, let doc = pdf.document,
                          let result = doc.findString(query, fromSelection: pdf.currentSelection, withOptions: .caseInsensitive)
                            ?? doc.findString(query, fromSelection: nil, withOptions: .caseInsensitive) else {
                        NSSound.beep()
                        return
                    }
                    pdf.setCurrentSelection(result, animate: true)
                    pdf.go(to: result)
                }
                Button { pdf.zoomOut(nil) } label: { Image(systemName: "minus.magnifyingglass") }
                    .help(Text("inspector.files.image.zoom_out"))
                    .accessibilityLabel(Text("inspector.files.image.zoom_out"))
                Button { pdf.zoomIn(nil) } label: { Image(systemName: "plus.magnifyingglass") }
                    .help(Text("inspector.files.image.zoom_in"))
                    .accessibilityLabel(Text("inspector.files.image.zoom_in"))
            }.buttonStyle(.borderless).padding(10)
            CanvasView(pdf: pdf)
        }
        .onAppear {
            pdf.autoScales = true
            pdf.document = PDFDocument(url: url)
            total = pdf.document?.pageCount ?? 0
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged, object: pdf)) { _ in
            if let current = pdf.currentPage, let document = pdf.document { page = document.index(for: current) + 1 }
        }
    }
    struct CanvasView: NSViewRepresentable {
        let pdf: PDFView
        func makeNSView(context: Context) -> PDFView { pdf }
        func updateNSView(_ view: PDFView, context: Context) {}
    }
}

private struct ArchiveEntry: Identifiable, Sendable {
    let id: String
    let name: String
    let children: [Self]?

    // List only. Never extract untrusted archive members to the workspace.
    static func list(_ url: URL) -> [Self] {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zipinfo")
        process.arguments = ["-1", url.path]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        var data = Data()
        while let chunk = try? pipe.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
            data.append(chunk)
            if data.count > 1_048_576 { process.terminate(); return [] }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [] }
        let paths = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard paths.count <= 10_000 else { return [] }
        func group(_ parts: [ArraySlice<Substring>], prefix: String) -> [Self] {
            let groups = Dictionary(grouping: parts, by: { String($0.first!) })
            return groups.keys.sorted().map { name in
                let id = prefix + "/" + name
                let children = (groups[name] ?? []).map { $0.dropFirst() }.filter { !$0.isEmpty }
                return Self(id: id, name: name, children: children.isEmpty ? nil : group(children, prefix: id))
            }
        }
        let components = paths.map { $0.split(separator: "/")[...] }
        guard components.allSatisfy({ !$0.isEmpty && $0.count <= 32 }) else { return [] }
        return group(components, prefix: "")
    }
}

private enum DatabaseReader {
    static func read(_ url: URL, table: String?) -> PreviewTable? {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(url.absoluteString + "?mode=ro&immutable=1", &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }
        sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, 2_097_152)
        sqlite3_exec(handle, "PRAGMA trusted_schema=OFF", nil, nil, nil)
        let sql: String
        if let table {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            sql = "SELECT * FROM main.\"\(escaped)\" LIMIT 501"
        } else {
            sql = "SELECT name FROM pragma_table_list WHERE schema='main' AND type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name LIMIT 501"
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_stmt_readonly(stmt) != 0 else { return nil }
        let indices = 0..<sqlite3_column_count(stmt)
        let columns = indices.map { String(cString: sqlite3_column_name(stmt, $0)) }
        var rows = [[String]]()
        var size = 0
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { return nil }
            if rows.count == 500 || size >= 2_097_152 {
                return PreviewTable(columns: columns, rows: rows, truncated: true)
            }
            rows.append(indices.map { i in
                if sqlite3_column_type(stmt, i) == SQLITE_BLOB { return "BLOB · \(sqlite3_column_bytes(stmt, i)) B" }
                guard let ptr = sqlite3_column_text(stmt, i) else { return "NULL" }
                let count = Int(sqlite3_column_bytes(stmt, i))
                size += count
                return String(decoding: UnsafeBufferPointer(start: ptr, count: min(count, 4096)), as: UTF8.self) + (count > 4096 ? "…" : "")
            })
        }
        return PreviewTable(columns: columns, rows: rows)
    }
}
