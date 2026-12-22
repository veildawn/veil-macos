import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

struct SkillArtwork: View {
    let name: String
    let size: CGFloat

    // Only use images shipped with Veil, even when a package introduces new names.
    private static let icons: [String: NSImage] = {
        let urls = Bundle.main.urls(forResourcesWithExtension: "png", subdirectory: "SkillIcons") ?? []
        return Dictionary(uniqueKeysWithValues: urls.map { url in
            let image = NSImage(byReferencing: url)
            return (url.deletingPathExtension().lastPathComponent, image)
        })
    }()

    private static let available = Set(icons.keys)

    static func commandIcon(_ name: String, isSkill: Bool) -> Image {
        let asset = SlashCommandArtwork.asset(for: name, isSkill: isSkill, available: available)
        if let icon = icons[asset] ?? icons["fallback"] {
            return Image(nsImage: icon)
        }
        return Image(systemName: "puzzlepiece.extension")
    }

    var body: some View {
        Group {
            let asset = SlashCommandArtwork.asset(for: name, isSkill: true, available: Self.available)
            if let icon = Self.icons[asset] ?? Self.icons["fallback"] {
                Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "puzzlepiece.extension")
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

enum SkillGuide: String {
    case impeccable = "Impeccable"
    case mattPocock = "Matt Pocock"
    case anthropicDocuments = "Anthropic Documents"
    case unslop = "Unslop"

    init?(skill: VPSkill) {
        guard !skill.builtinVersion.isEmpty else { return nil }
        switch skill.source {
        case "pbakaus/impeccable": self = .impeccable
        case "mattpocock/skills": self = .mattPocock
        case "anthropics/skills": self = .anthropicDocuments
        case "heydamir/unslop": self = .unslop
        default: return nil
        }
    }

    var artwork: String {
        switch self {
        case .impeccable: "impeccable"
        case .mattPocock: "mattpocock"
        case .anthropicDocuments: "anthropic-docs"
        case .unslop: "unslop"
        }
    }

    var displayName: String {
        switch self {
        case .impeccable: rawValue
        case .mattPocock: String(localized: "library.skills.matt")
        case .anthropicDocuments: String(localized: "library.skills.anthropic_docs")
        case .unslop: rawValue
        }
    }

    var url: URL? {
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        return Bundle.main.url(forResource: rawValue, withExtension: "pdf", subdirectory: "SkillGuides/\(language)")
            ?? Bundle.main.url(forResource: rawValue, withExtension: "pdf", subdirectory: "SkillGuides/en")
    }
}

struct SkillGuideButton: View {
    let guide: SkillGuide
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            HStack(spacing: 10) {
                SkillArtwork(name: "guide", size: 27)
                Text("library.skills.guide").font(.body.weight(.medium))
                Spacer()
                Text(verbatim: guide.displayName).font(.callout).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $presented) {
            let url = guide.url
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    SkillArtwork(name: guide.artwork, size: 28)
                    Text(verbatim: guide.displayName).font(.headline)
                    Text("library.skills.guide").foregroundStyle(.secondary)
                    Spacer()
                    if let url {
                        ShareLink(item: url) {
                            Label("library.skills.share", systemImage: "square.and.arrow.up")
                        }.labelStyle(.iconOnly).help(Text("library.skills.share"))
                    }
                    Button("action.done") { presented = false }.keyboardShortcut(.cancelAction)
                }.padding(14)
                Divider()
                if let url {
                    PDFReader(url: url)
                } else {
                    ContentUnavailableView("inspector.files.unavailable.title", systemImage: "doc.badge.ellipsis")
                }
            }
            .frame(width: 650, height: min(850, (NSScreen.main?.visibleFrame.height ?? 830) - 110))
        }
    }
}
