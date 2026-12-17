import CryptoKit
import Foundation
import VeilEngine
import VeilProtocol

/// Only the adapter knows how to locate image bytes in its own record.
struct HistoryImageRecord: Equatable, Sendable {
    typealias Extract = @Sendable ([String: Any]) -> [String]
    let line: Int
    let digest: SHA256.Digest
    let extract: Extract
    let load: (@Sendable () throws -> [String])?

    init?(values: [String], load: @escaping @Sendable () throws -> [String]) {
        guard !values.isEmpty else { return nil }
        self.line = 0
        self.digest = Self.hash(values)
        self.extract = { _ in [] }
        self.load = load
    }

    init?(_ object: [String: Any], line: Int, extract: @escaping Extract) {
        let images = extract(object)
        guard !images.isEmpty else { return nil }
        self.load = nil
        self.line = line
        self.digest = Self.hash(images)
        self.extract = extract
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line == rhs.line && lhs.digest == rhs.digest
    }

    static func hash(_ images: [String]) -> SHA256.Digest {
        var hash = SHA256()
        for image in images {
            hash.update(data: Data("\(image.utf8.count):".utf8))
            hash.update(data: Data(image.utf8))
        }
        return hash.finalize()
    }
}

extension HistorySessionCandidate {
    /// Don't retain base64 in the picker cache or write blobs during discovery.
    func materialize(offset: Int, blobs: Blobs) throws -> [ImportedMessage] {
        var result = Array(messages.dropFirst(offset))
        func attach(_ values: [String], at index: Int, record: HistoryImageRecord) throws {
            guard HistoryImageRecord.hash(values) == record.digest else { throw DomainError(VPErrorCode.commandConflict) }
            for (position, value) in values.prefix(Blobs.maxPerMessage).enumerated() {
                let ref: AttachmentRef
                if let image = Self.image(value) {
                    ref = try blobs.put(fileName: "image-\(position + 1).\(image.ext)", mediaType: "image/" + image.ext, data: image.data)
                } else if value.hasPrefix("data:text/x-patch;base64,"),
                          let bytes = Data(base64Encoded: String(value.dropFirst("data:text/x-patch;base64,".count))),
                          bytes.count <= Blobs.maxBytes, String(data: bytes, encoding: .utf8) != nil {
                    ref = try blobs.put(fileName: "attachment-\(position + 1).patch", mediaType: "text/x-patch", data: bytes)
                } else { continue }
                result[index].attachments.append(ref)
            }
        }
        for (index, record) in imageRecords where index >= offset {
            if let load = record.load { try attach(load(), at: index - offset, record: record) }
        }
        let records = Dictionary(uniqueKeysWithValues: imageRecords.compactMap { index, record in
            index >= offset && record.load == nil ? (record.line, (index - offset, record)) : nil
        })
        guard !records.isEmpty else { return result }
        var number = 0
        var found = 0
        var failure: Error?
        try HistoryImporter.transcriptLines(filePath, prefixPage: prefixPage) { data, _ in
            number += 1
            guard let (index, record) = records[number], failure == nil,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let images = record.extract(object)
            found += 1
            do {
                try attach(images, at: index, record: record)
            } catch { failure = error }
        }
        if let failure { throw failure }
        guard found == records.count else { throw DomainError(VPErrorCode.commandConflict) }
        return result
    }

    private static func image(_ value: String) -> (ext: String, data: Data)? {
        guard value.utf8.count <= Blobs.maxBytes * 4 / 3 + 64, let comma = value.firstIndex(of: ","),
              let data = Data(base64Encoded: String(value[value.index(after: comma)...])), data.count <= Blobs.maxBytes else { return nil }
        switch value[..<comma] {
        case "data:image/png;base64" where data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]): return ("png", data)
        case "data:image/jpeg;base64" where data.starts(with: [255, 216, 255]): return ("jpeg", data)
        case "data:image/gif;base64" where data.starts(with: "GIF8".utf8): return ("gif", data)
        case "data:image/webp;base64" where data.starts(with: "RIFF".utf8) && data.dropFirst(8).starts(with: "WEBP".utf8): return ("webp", data)
        default: return nil
        }
    }
}
