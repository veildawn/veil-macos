@preconcurrency import AVFoundation
import Foundation
import ImageIO
import VeilEngine
import VeilProtocol

extension CodexMapping {
    /// turn/start and turn/steer share UserInput. Always preserve the original
    /// reference, even when AVFoundation cannot decode the container.
    static func mediaInput(_ items: [TurnInput], skills: [String: CodexSkillEntry] = [:]) async -> JSONValue {
        var blocks = input(items, skills: skills).array ?? []
        var remaining = 8
        for item in items where item.handoffFrom == nil {
            for file in item.attachments where file.mediaType.hasPrefix("video/") && remaining > 0 {
                guard let path = file.path, path.hasPrefix("/") else { continue }
                let asset = AVURLAsset(url: URL(fileURLWithPath: path), options: [
                    AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
                ])
                guard let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0,
                      seconds < 1e9, (try? await asset.loadTracks(withMediaType: .video).isEmpty) == false else { continue }
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 960, height: 960)
                generator.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
                generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
                let count = min(remaining, 4, Int(ceil(seconds * 2)))
                for index in 0..<count {
                    let time = CMTime(seconds: seconds * (Double(index) + 0.5) / Double(count), preferredTimescale: 600)
                    guard !Task.isCancelled, let frame = try? await generator.image(at: time),
                          frame.actualTime.seconds.isFinite else { continue }
                    let data = NSMutableData()
                    guard let sink = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { continue }
                    CGImageDestinationAddImage(sink, frame.image, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
                    guard CGImageDestinationFinalize(sink), data.length <= 512 * 1024 else { continue }
                    let stamp: JSONValue = ["video": .string(file.fileName), "sampleSeconds": .double(frame.actualTime.seconds)]
                    guard let label = try? stamp.serialized() else { continue }
                    blocks.append(["type": "text", "text": .string(String(decoding: label, as: UTF8.self))])
                    blocks.append(["type": "image", "url": .string("data:image/jpeg;base64," + (data as Data).base64EncodedString())])
                    remaining -= 1
                }
            }
        }
        return .array(blocks)
    }
}
