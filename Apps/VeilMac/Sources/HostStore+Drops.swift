import Foundation

extension HostStore {
    /// Use the same attachment handling as dragging the image into the composer.
    func quoteImage(_ url: URL, in threadID: String) {
        let path = url.standardizedFileURL
        guard !draft(for: threadID).attachments.contains(where: { $0.sourceURL?.standardizedFileURL == path }),
              droppedURLsByThread[threadID]?.contains(where: { $0.standardizedFileURL == path }) != true else { return }
        enqueueDroppedURLs([url], for: threadID)
    }

    func enqueueDroppedURLs(_ urls: [URL], for threadID: String) {
        let valid = urls.filter { $0.isFileURL && !$0.hasDirectoryPath }
        guard !valid.isEmpty, !threadID.isEmpty else { return }
        droppedURLsByThread[threadID, default: []].append(contentsOf: valid)
    }

    func consumeDroppedURLs(for threadID: String) -> [URL] {
        guard let urls = droppedURLsByThread.removeValue(forKey: threadID), !urls.isEmpty else {
            return []
        }
        return urls
    }
}
