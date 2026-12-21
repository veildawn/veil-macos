import CryptoKit
import Foundation

/// The Host owns the weights. Changing a preference never starts a download.
actor SummaryModel {
    static let source = URL(string: "https://huggingface.co/unsloth/Qwen3.5-0.8B-GGUF/resolve/6ab461498e2023f6e3c1baea90a8f0fe38ab64d0/Qwen3.5-0.8B-Q4_K_M.gguf")!
    static let digest = "bd258782e35f7f458f8aced1adc053e6e92e89bc735ba3be89d38a06121dc517"
    static let byteCount = 532_517_120
    let file: URL
    private(set) var percent: UInt32 = 0
    private let runner = SummaryInference()
    private var download: Task<Void, Never>?
    private var generation = 0
    private var failed = false
    private var verifiedOnDisk = false

    init(directory: String) {
        file = URL(fileURLWithPath: directory).appendingPathComponent("models/\(Self.digest).gguf")
    }

    var state: String {
        if download != nil { return "downloading" }
        if failed { return "failed" }
        return FileManager.default.fileExists(atPath: file.path) ? "ready" : "missing"
    }

    func setInstalled(_ install: Bool) async throws {
        let fm = FileManager.default
        if !install {
            generation += 1
            download?.cancel()
            download = nil
            failed = false
            verifiedOnDisk = false
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            await runner.unload()
            return
        }
        guard download == nil, state != "ready" else { return }
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        generation += 1
        let ticket = generation
        percent = 0
        download = Task(priority: .utility) {
            defer { if ticket == generation { download = nil } }
            do {
                let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? fm.removeItem(at: temp) }
                try await fetch(to: temp)
                guard try await Self.verified(temp) else { throw URLError(.cannotDecodeContentData) }
                guard ticket == generation else { return }
                if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
                try fm.moveItem(at: temp, to: file)
                verifiedOnDisk = true
                failed = false
            } catch {
                if ticket == generation { failed = true }
            }
        }
    }

    // Bound the cost of retrying a dropped connection. Only a verified file is installed.
    private func fetch(to destination: URL) async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        try Data().write(to: destination)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var offset = 0
        var retries = 0
        while offset < Self.byteCount {
            try Task.checkCancellation()
            let end = min(offset + 8 * 1024 * 1024, Self.byteCount) - 1
            var request = URLRequest(url: Self.source)
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            do {
                let (part, response) = try await session.download(for: request)
                defer { try? FileManager.default.removeItem(at: part) }
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                if http.statusCode == 200, offset == 0 {
                    // A server may ignore Range and return the entire file.
                    try output.close()
                    try FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: part, to: destination)
                    return
                }
                guard http.statusCode == 206,
                      http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(end)/\(Self.byteCount)"
                else { throw URLError(.badServerResponse) }
                let bytes = try Data(contentsOf: part)
                guard bytes.count == end - offset + 1 else { throw URLError(.networkConnectionLost) }
                try output.write(contentsOf: bytes)
                offset += bytes.count
                percent = UInt32(offset * 100 / Self.byteCount)
                retries = 0
            } catch is URLError {
                guard retries < 2 else { throw URLError(.cannotLoadFromNetwork) }
                retries += 1
                try await Task.sleep(for: .seconds(retries))
            }
        }
    }

    nonisolated static func verified(_ file: URL) async throws -> Bool {
        let stream = try FileHandle(forReadingFrom: file)
        defer { try? stream.close() }
        var hash = SHA256()
        while let chunk = try stream.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == digest
    }

    func generate(_ prompt: String, limit: Int, prefill: String = "") async -> String? {
        guard state == "ready", !Task.isCancelled else { return nil }
        let ticket = generation
        do {
            if !verifiedOnDisk {
                let valid = try await Self.verified(file)
                guard ticket == generation else { return nil }
                guard valid else { throw CocoaError(.fileReadCorruptFile) }
                verifiedOnDisk = true
            }
            let result = try await runner.generate(file: file, prompt: prompt, limit: limit, prefill: prefill)
            return ticket == generation ? result : nil
        } catch {
            if ticket == generation && !Task.isCancelled { failed = true }
            return nil
        }
    }
}
