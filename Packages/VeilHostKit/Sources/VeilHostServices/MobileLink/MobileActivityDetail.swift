import Darwin
import Foundation
import ImageIO
import VeilEngine
import VeilProtocol

extension MobileRemoteGateway {
    // Independent from the local item.body route. A phone names a timeline item,
    // never a command, blob, workspace or file to open.
    func activityDetail(_ request: VPItemBodyRequest) async throws -> VPItemBodyResponse {
        let media = !request.mobileMediaDigest.isEmpty
        let original = request.mobileOriginalImage
        guard permitted(), !(media && original), grant.permits(request.mobileThreadID),
              media || original || request.mobileMediaOffset == 0,
              !request.mobileMediaPreview || (media && request.mobileMediaOffset == 0),
              !request.subagentContext, request.beforeStep == 0,
              let id = ItemID(validating: request.itemID), let record = try host.store.item(id),
              record.item.threadID.rawValue == request.mobileThreadID
        else { throw MobilePairingWire.Failure.unauthorized }
        let item = record.item
        var reply = VPItemBodyResponse()
        if media {
            guard item.kind == .assistantMessage, item.status == .completed,
                  let thread = try host.store.thread(item.threadID),
                  item.ordinal > (thread.importedThroughOrdinal ?? 0)
            else { throw MobilePairingWire.Failure.unauthorized }
            let workspace = thread.workspace.path
            let result = request.mobileMediaPreview
                ? await Self.messagePreview(record.text, request: request, workspace: workspace, sentAt: item.updatedAt)
                : Self.messageMedia(record.text, request: request, workspace: workspace, sentAt: item.updatedAt)
            guard let result else { throw MobilePairingWire.Failure.unauthorized }
            reply = result
        } else if !original, grant.canViewDetails, item.kind == .fileChange,
                  let thread = try host.store.thread(item.threadID),
                  item.ordinal > (thread.importedThroughOrdinal ?? 0) {
            reply.mobileFiles = await filePreviews(item, thread: thread)
        } else if !original, item.kind == .command, let command = item.command {
            let limit = 256 * 1024
            reply.command = command.command
            var output: (data: Data, truncated: Bool)?
            if item.status == .inProgress, let nativeID = item.nativeID, let turn = item.turnID,
               let session = await host.processor.read({ $0.turns[turn]?.sessionID }) {
                output = await host.commandOutput.snapshotBytes(sessionID: session, nativeItemID: nativeID)
            } else if let blob = command.outputBlobID {
                output = host.blobs.read(blobID: blob, maxBytes: limit)
            }
            let data = output?.data ?? Data((command.outputSummary ?? record.text).utf8)
            reply.text = String(decoding: data.suffix(limit), as: UTF8.self)
            reply.truncated = output?.truncated == true || data.count > limit ||
                (command.outputBytes ?? 0) > UInt64(data.count)
        } else if item.kind == .toolCall, item.status == .completed, let tool = item.toolCall,
                  tool.server?.isEmpty != false,
                  ["imageview", "image_view", "view_image"].contains(tool.tool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
                  let argument = tool.argumentsSummary, let thread = try host.store.thread(item.threadID),
                  item.ordinal > (thread.importedThroughOrdinal ?? 0) {
            if original {
                guard let (bytes, _) = Self.imageData(argument, workspace: thread.workspace.path, viewedAt: item.updatedAt),
                      request.mobileMediaOffset < bytes.count else { throw MobilePairingWire.Failure.unauthorized }
                reply.mediaSize = UInt64(bytes.count)
                reply.mediaChunk = Data(bytes.dropFirst(Int(request.mobileMediaOffset)).prefix(4 << 20))
            } else if let image = Self.viewedImage(argument, workspace: thread.workspace.path, viewedAt: item.updatedAt) {
                reply.imageJpeg = image
            }
        } else {
            throw MobilePairingWire.Failure.unauthorized
        }
        guard permitted() else { throw MobilePairingWire.Failure.unauthorized }
        return reply
    }

    static func relativeFile(_ path: String, root: String?) -> String? {
        var value = path
        if value.hasPrefix("/") {
            guard let root, root != "/", value.hasPrefix(root + "/") else { return nil }
            value.removeFirst(root.count + 1)
        }
        if value.hasPrefix("./") { value.removeFirst(2) }
        guard !value.isEmpty, !value.hasPrefix("/"), !value.utf8.contains(0),
              !value.split(separator: "/").contains("..") else { return nil }
        return value
    }

    private func filePreviews(_ item: ItemRecord, thread: ThreadRecord) async -> [VPMobileFilePreview] {
        let changes = item.fileChanges ?? []
        let paths = changes.map { Self.relativeFile($0.path, root: thread.workspace.path) }
        var files = zip(changes, paths).map { change, path in
            VPMobileFilePreview.with {
                $0.path = path ?? String(change.path.split(separator: "/").last ?? "")
                $0.patch = change.preview ?? ""
                $0.truncated = change.previewTruncated == true
            }
        }
        // The final net diff may differ from a sequence of proposals. Never
        // fall back to HEAD, the working tree, or a path supplied by the phone.
        guard item.status == .completed, let id = item.turnID, let root = thread.workspace.path,
              let turn = try? host.store.turns(in: thread.id).first(where: { $0.id == id }),
              turn.status.isTerminal, let before = turn.checkpointBefore, let after = turn.checkpointAfter,
              !before.isEmpty, !after.isEmpty, permitted() else { return files }
        var allowed = Set(paths.compactMap { $0 })
        if thread.workspaceMode == .main { allowed.formIntersection(turn.attributedPaths ?? []) }
        guard !allowed.isEmpty,
              let diff = try? await host.workspace().diff(workspace: root, .revisions(from: before, to: after),
                  allowedPaths: allowed, limits: .init(totalLines: 2000, maxBodyBytes: 256 * 1024)) else { return files }
        let net = VPMap.diff(diff, source: .turn, turnID: id)
        var seen = Set<String>()
        for i in files.indices {
            guard let path = paths[i], allowed.contains(path), seen.insert(path).inserted,
                  let match = net.files.first(where: { $0.path == path }),
                  match.oldPath.isEmpty || allowed.contains(match.oldPath) else { continue }
            files[i].turnFile = match
        }
        return files
    }

    // Only render the recorded image inside this workspace or a local temporary
    // directory. The original and thumbnail use the same file checks.
    static func imageData(_ argument: String, workspace: String?, viewedAt: Date) -> (Data, CGImageSource)? {
        var path = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        if let args = try? JSONSerialization.jsonObject(with: Data(argument.utf8)) as? [String: Any] {
            let keys = ["file_path", "path", "Path", "filePath", "target_file", "TargetFile", "targetFile", "filename"]
            guard let value = keys.lazy.compactMap({ args[$0] as? String }).first(where: { !$0.isEmpty }) else { return nil }
            path = value
        }
        let limit = 24 << 20
        guard let (handle, size) = openMedia(path, workspace: workspace, before: viewedAt, limit: limit) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit), data.count == size,
              let source = verifiedImage(data) else { return nil }
        return (data, source)
    }

    static func viewedImage(_ argument: String, workspace: String?, viewedAt: Date) -> Data? {
        guard let (_, source) = imageData(argument, workspace: workspace, viewedAt: viewedAt) else { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 384] as [CFString: Any]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return jpeg(image)
    }

    static func jpeg(_ image: CGImage) -> Data? {
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination), bytes.length <= 2 << 20 else { return nil }
        return bytes as Data
    }

    static func openMedia(_ source: String, workspace: String?, before viewedAt: Date, limit: Int) -> (FileHandle, Int)? {
        var path = source
        guard !path.isEmpty, !path.utf8.contains(0), !path.split(separator: "/").contains("..") else { return nil }
        if !path.hasPrefix("/") {
            guard let workspace else { return nil }
            path = workspace + "/" + path
        }
        func normalize(_ value: String) -> String {
            value.hasPrefix("/tmp/") || value.hasPrefix("/var/") ? "/private" + value : value
        }
        path = normalize(path)
        let roots = [workspace, "/private/tmp", NSTemporaryDirectory()].compactMap { $0 }
        guard roots.contains(where: { root in
            let prefix = normalize(root.hasSuffix("/") ? root : root + "/")
            return prefix != "/" && prefix.hasPrefix("/") && path.utf8.starts(with: prefix.utf8)
        }) else { return nil }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_size > 0, info.st_size <= limit else {
            try? handle.close()
            return nil
        }
        // Existing screenshots and recordings can finish writing after the
        // reply. Fall back to change time if creation time is unavailable.
        let timestamp = info.st_birthtimespec.tv_sec > 0 ? info.st_birthtimespec : info.st_ctimespec
        guard Double(timestamp.tv_sec) + Double(timestamp.tv_nsec) / 1e9 <= viewedAt.timeIntervalSince1970 else {
            try? handle.close()
            return nil
        }
        return (handle, Int(info.st_size))
    }
}
