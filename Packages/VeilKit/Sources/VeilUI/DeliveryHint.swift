import VeilProtocol
import SwiftUI

public enum DeliveryHint: Equatable, Sendable {
    case queueOnly, file, samples, video, image
    case modelSwitch(String)

    public static func attachment(media: VPSteeringMedia, types: [String], steering: Bool) -> Self? {
        if types.contains(where: { $0.hasPrefix("video/") }) {
            switch media {
            case .sampledVideo: return .samples
            case .video: return .video
            default: return .file
            }
        }
        guard steering, !types.isEmpty else { return nil }
        if media == .reference { return .file }
        if media == .conditionalImage, types.contains(where: { $0.hasPrefix("image/") }) { return .image }
        if media != .video, types.contains(where: { !$0.hasPrefix("image/") }) { return .file }
        return nil
    }

    public var text: Text {
        switch self {
        case let .modelSwitch(target): Text("delivery.model_switch \(target)", bundle: .module)
        case .queueOnly: Text("delivery.queue_only", bundle: .module)
        case .file: Text("delivery.reference", bundle: .module)
        case .samples: Text("delivery.samples", bundle: .module)
        case .video: Text("delivery.video", bundle: .module)
        case .image: Text("delivery.image", bundle: .module)
        }
    }

    var symbol: String {
        switch self {
        case .modelSwitch: "arrow.right.arrow.left"
        case .queueOnly: "clock"
        case .file: "link"
        case .samples: "film.stack"
        case .video: "video"
        case .image: "photo"
        }
    }
}

public struct DeliveryHintRow: View {
    let hint: DeliveryHint
    public init(_ hint: DeliveryHint) { self.hint = hint }

    public var body: some View {
        let warning = hint == .queueOnly
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: hint.symbol)
                .foregroundStyle(warning ? Color.orange : Color.accentColor)
                .accessibilityHidden(true)
            hint.text.fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12, weight: .medium))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
        .padding(.horizontal, 10)
        .background((warning ? Color.orange : Color.accentColor).opacity(0.085), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}
