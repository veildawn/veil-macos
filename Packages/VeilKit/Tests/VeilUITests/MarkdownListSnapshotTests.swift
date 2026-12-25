import AppKit
import SwiftUI
import Testing
@testable import VeilUI

/// Opt-in: renders lists as the stacked items they used to be and as the
/// merged text view, side by side (`VEIL_LIST_SNAPSHOTS=<dir>`).
@Suite struct MarkdownListSnapshotTests {
    private static let directory = ProcessInfo.processInfo.environment["VEIL_LIST_SNAPSHOTS"]

    /// The list layout before the items shared one text view.
    private struct LegacyList: View {
        let items: [MarkdownListItem]
        let checklist: Bool
        let fontSize: CGFloat
        let muted: Bool

        var body: some View {
            MarkdownStack(count: items.count, spacing: checklist ? 7 : 9) {
                ForEach(items.indices, id: \.self) { index in
                    let item = items[index]
                    let step = checklist ? MarkdownStep(item) : nil
                    let size = step == nil ? fontSize : fontSize - 1
                    HStack(alignment: .top, spacing: 8) {
                        if let step {
                            Image(systemName: step.symbol)
                                .font(.system(size: size))
                                .foregroundStyle(step == .active || step == .done ? Color.teal : VeilTheme.tertiaryText)
                                .frame(width: size + 2, height: ceil(size * 1.35))
                        } else if let checked = item.checked {
                            Image(systemName: checked ? "checkmark.square.fill" : "square")
                                .font(.system(size: fontSize - 1))
                                .foregroundStyle(checked ? VeilTheme.accent : VeilTheme.secondaryText)
                                .frame(height: ceil(size * 1.35))
                        } else if item.isOrdered {
                            Text(verbatim: item.marker)
                                .font(.system(size: fontSize).monospacedDigit())
                                .foregroundStyle(VeilTheme.secondaryText)
                                .frame(minWidth: 16, alignment: .trailing)
                                .frame(height: ceil(size * 1.35))
                        } else {
                            Text(verbatim: item.depth == 0 ? "•" : "◦")
                                .font(.system(size: fontSize))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .frame(minWidth: 10, alignment: .center)
                                .frame(height: ceil(size * 1.35))
                        }
                        MarkdownMediaContent(source: step?.title(item.text) ?? item.text) { segment in
                            InlineText(segment, size: size, weight: step == .active ? .medium : .regular,
                                       muted: muted || step == .done || step == .skipped).equatable()
                        }
                    }
                    .padding(.leading, CGFloat(item.depth) * 18)
                }
            }
        }
    }

    @Test(.enabled(if: Self.directory != nil)) @MainActor
    func compare() throws {
        VeilScrollbars.install()
        _ = NSApplication.shared
        NSApp.appearance = ProcessInfo.processInfo.environment["VEIL_LIST_SNAPSHOTS_DARK"].map { _ in NSAppearance(named: .darkAqua)! }
            ?? NSAppearance(named: .aqua)!
        let directory = try #require(Self.directory)
        let samples: [(String, String, Bool)] = [
            ("bullets", "- 整体节奏偏慢，中午留一小时喝茶，不赶打卡。路线可以按天气调整，下雨时把平江路换成苏州博物馆。\n- 08:30 拙政园\n- 11:00 茶馆", false),
            ("ordered", "1. Copy this:\n2. Then push the branch to `origin`\n10. 最后一步比较长，用来检查换行之后第二行是否与第一项的文字左对齐，而不是顶到序号下面。", false),
            ("tasks", "- [x] Read the project files\n- [ ] Run `make test`\n- [ ] Deploy", false),
            ("steps", "- [x] Read\n- ◉ Check the plan carefully\n- ↷ Skip\n- [ ] Deploy", true),
            ("nested", "- Sources\n  - Example.swift\n  - `README.md`\n- Tests", false),
            ("inline", "- See [Decider.swift](file:///Packages/VeilHostKit/Sources/VeilEngine/Decider.swift) for details\n- Item with **bold** and *italic* text", false),
        ]
        let width: CGFloat = 420
        let dark = ProcessInfo.processInfo.environment["VEIL_LIST_SNAPSHOTS_DARK"] != nil
        var report: [String] = []
        for (name, source, checklist) in samples {
            guard case let .list(items) = MarkdownParser.blocks(source)[0] else {
                Issue.record("Expected a list in \(name)")
                continue
            }
            var images: [NSBitmapImageRep] = []
            var heights: [CGFloat] = []
            for legacy in [true, false] {
                let content: AnyView = legacy
                    ? AnyView(LegacyList(items: items, checklist: checklist, fontSize: 14, muted: false))
                    : AnyView(MarkdownListView(items: items, checklist: checklist, fontSize: 14, muted: false))
                let host = NSHostingView(rootView: content.frame(width: width).fixedSize(horizontal: false, vertical: true).padding(12))
                let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: width + 24, height: 400),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host
                window.orderBack(nil)
                host.layoutSubtreeIfNeeded()
                let height = host.fittingSize.height
                heights.append(height)
                host.frame = NSRect(x: 0, y: 0, width: width + 24, height: height)
                host.layoutSubtreeIfNeeded()
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                images.append(rep)
            }
            let panel = width + 24
            let canvas = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(panel) * 4 + 24, pixelsHigh: Int(max(heights[0], heights[1]) * 2),
                                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
            (dark ? NSColor(calibratedWhite: 0.12, alpha: 1) : .white).setFill()
            NSRect(x: 0, y: 0, width: canvas.pixelsWide, height: canvas.pixelsHigh).fill()
            let left = NSRect(x: 0, y: 0, width: panel * 2, height: heights[0] * 2)
            let right = NSRect(x: panel * 2 + 24, y: 0, width: panel * 2, height: heights[1] * 2)
            images[0].draw(in: left, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
            images[1].draw(in: right, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
            NSColor.systemRed.setFill()
            NSRect(x: 0, y: heights[0] * 2 - 2, width: panel * 2, height: 2).fill()
            NSRect(x: right.minX, y: heights[1] * 2 - 2, width: panel * 2, height: 2).fill()
            NSGraphicsContext.restoreGraphicsState()
            try #require(canvas.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "\(directory)/\(name).png"))
            report.append("\(name): legacy=\(heights[0]) merged=\(heights[1])")
        }
        for size in [13.0, 14.0] {
            let font = NSFont.systemFont(ofSize: size)
            print(String(format: "FONT %.0f ascender=%.3f descender=%.3f leading=%.3f lineHeight=%.2f cell=%.2f", size,
                         font.ascender, font.descender, font.leading, font.boundingRectForFont.height, (size * 1.35).rounded()))
        }
        print("LISTSNAPSHOT\n" + report.joined(separator: "\n"))
    }
}
