import Foundation

extension Handoff {
    /// Pick recent user files first, preserving the order within each message.
    /// References with no path failed host validation. Never serialize paths in
    /// the receipt, which is visible to clients and later timeline readers.
    struct Attachments {
        private enum Identity: Hashable {
            case blob(String)
            case file(String)

            init?(_ ref: AttachmentRef) {
                if !ref.blobID.isEmpty { self = .blob(ref.blobID) }
                else if let path = ref.path, !path.isEmpty { self = .file(path) }
                else { return nil }
            }
        }

        var files: [AttachmentRef] = []
        var omitted = 0
        var section = ""

        init(entries: [Entry], selected: Set<UInt64>, current: [AttachmentRef], limit: Int) {
            var seen = Set(current.compactMap(Identity.init))
            var slots = max(0, 10 - current.count)
            var bytes: UInt64 = 12 * 1024 * 1024
            for file in current { bytes -= min(bytes, file.byteSize) }
            var lines: [String] = []
            for entry in entries.reversed() {
                let item = entry.item
                guard item.kind == .userMessage, item.status != .interrupted,
                      let refs = item.attachments, selected.contains(item.ordinal) else { continue }
                for file in refs {
                    let key = Identity(file)
                    if let key, seen.contains(key) { continue }
                    guard let key, file.path?.isEmpty == false, slots > 0, file.byteSize <= bytes else {
                        omitted += 1
                        continue
                    }
                    seen.insert(key)
                    slots -= 1
                    bytes -= file.byteSize
                    files.append(file)
                    let name = clip(file.fileName, 96).components(separatedBy: .newlines).joined(separator: " ")
                    lines.append("- #\(files.count) (ordinal=\(item.ordinal)) \(neutralizeDelimiters(name))")
                }
            }
            if !lines.isEmpty {
                section = "## Earlier user attachments (in delivery order)\n" + lines.joined(separator: "\n")
            }
            if section.count > limit {
                omitted += files.count
                files.removeAll()
                section = ""
            }
            if omitted > 0 {
                let note = "\(omitted) earlier attachments unavailable or over budget. Ask for them again if needed."
                if section.count + note.count + 1 <= limit { section += (section.isEmpty ? "" : "\n") + note }
            }
        }
    }
}
