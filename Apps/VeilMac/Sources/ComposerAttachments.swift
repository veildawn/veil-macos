import AppKit
import SwiftUI
import VeilUI

struct ComposerThumbnail: View {
    let image: NSImage
    let name: String
    let preview: () -> Void
    let remove: () -> Void
    @State private var hoveringRemove = false

    var body: some View {
        let height: CGFloat = 52
        let width = min(116, max(44, height * image.size.width / max(1, image.size.height)))
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: preview) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: width, height: height)
                .background(VeilTheme.surface)
                .clipShape(shape)
                .overlay(shape.strokeBorder(VeilTheme.primaryText.opacity(0.16), lineWidth: 1))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(Text(verbatim: name))
        .padding([.top, .trailing], 6)
        .overlay(alignment: .topTrailing) {
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 16, height: 16)
                    .background(Color(white: hoveringRemove ? 0.18 : 0.36), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 1))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringRemove = $0 }
            .help(Text("composer.attachment.remove"))
            .accessibilityLabel(Text("composer.attachment.remove"))
            .accessibilityValue(Text(verbatim: name))
        }
    }
}

struct ComposerReference<Content: View>: View {
    let name: String
    var removeLabel: LocalizedStringKey = "composer.chip.remove"
    let remove: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 4) {
            content
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle(cornerRadius: 4))
            .help(Text(removeLabel))
            .accessibilityLabel(Text(removeLabel))
            .accessibilityValue(Text(verbatim: name))
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .padding(.vertical, 2)
        .background(VeilTheme.primaryText.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct RefChip: View {
    let text: String
    let icon: String
    let remove: () -> Void

    var body: some View {
        ComposerReference(name: text, remove: remove) {
            HStack(spacing: 5) {
                Image(systemName: icon).foregroundStyle(VeilTheme.secondaryText)
                Text(verbatim: text).lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 12))
            .foregroundStyle(VeilTheme.primaryText)
            .frame(maxWidth: 220, alignment: .leading)
        }
    }
}
