import Darwin
import Foundation
import ImageIO
import VeilEngine
import VeilProtocol

extension MobileRemoteGateway {
    // Independent from the local item.body route. A phone names a timeline item,
    // never a command, blob, workspace or file to open.
    func activityDetail(_ request: VPItemBodyRequest) async throws -> VPItemBodyResponse {
        guard permitted(), grant.canViewDetails, grant.permits(request.mobileThreadID),
              !request.subagentContext, request.beforeStep == 0,
              let id = ItemID(validating: request.itemID), let record = try host.store.item(id),
              record.item.threadID.rawValue == request.mobileThreadID
        else { throw MobilePairingWire.Failure.unauthorized }
        let item = record.item
        var reply = VPItemBodyResponse()
        if item.kind == .command, let command = item.command {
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
                  tool.server?.isEmpty != false, ["imageview", "image_view", "view_image"].contains(tool.tool.lowercased()),
                  let argument = tool.argumentsSummary, let thread = try host.store.thread(item.threadID),
                  item.ordinal > (thread.importedThroughOrdinal ?? 0) {
            if let image = Self.viewedImage(argument, workspace: thread.workspace.path, viewedAt: item.updatedAt) {
                reply.imageJpeg = image
            }
        } else {
            throw MobilePairingWire.Failure.unauthorized
        }
        guard permitted() else { throw MobilePairingWire.Failure.unauthorized }
        return reply
    }

    // Only render the recorded image inside this workspace or a local temporary
    // directory. Refuse links, replacements and non-image content. Re-encoding
    // keeps EXIF, paths and the original file off the wire.
    static func viewedImage(_ argument: String, workspace: String?, viewedAt: Date) -> Data? {
        var path = argument
        if let args = try? JSONSerialization.jsonObject(with: Data(argument.utf8)) as? [String: Any] {
            guard let value = args["path"] as? String else { return nil }
            path = value
        }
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
        defer { try? handle.close() }
        var info = stat()
        let limit = 24 << 20
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_size > 0, info.st_size <= limit,
              Double(info.st_ctimespec.tv_sec) + Double(info.st_ctimespec.tv_nsec) / 1e9 <= viewedAt.timeIntervalSince1970,
              let data = try? handle.read(upToCount: limit), data.count == info.st_size,
              data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) || data.starts(with: [255, 216, 255]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(w), (1...16384).contains(h), w * h <= 48_000_000 else { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 1600] as [CFString: Any]
        let bytes = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination), bytes.length <= 2 << 20 else { return nil }
        return bytes as Data
    }
}
