import AppKit
import SwiftUI
import VeilClientRuntime
import VeilUI

enum MarkupTool: String, CaseIterable {
    case crop, pen, arrow, rect, text

    var symbol: String {
        switch self {
        case .crop: "crop"
        case .pen: "pencil"
        case .arrow: "arrow.up.right"
        case .rect: "rectangle"
        case .text: "character.textbox"
        }
    }

    var help: LocalizedStringKey {
        switch self {
        case .crop: "devices.crop"
        case .pen: "devices.pen"
        case .arrow: "devices.arrow"
        case .rect: "devices.rect"
        case .text: "devices.textTool"
        }
    }
}

struct MarkupStroke: Sendable {
    var tool: MarkupTool
    var color: Color
    var points: [CGPoint] // full-image pixel coordinates
    var label: String = ""
}

@MainActor
enum MarkupRenderer {
    static func png(base: CGImage, crop: CGRect?, strokes: [MarkupStroke]) -> Data? {
        let fullW = CGFloat(base.width), fullH = CGFloat(base.height)
        let bounds = CGRect(x: 0, y: 0, width: fullW, height: fullH)
        let box = (crop ?? bounds).integral.intersection(bounds)
        guard !box.isNull, box.width >= 1, box.height >= 1 else { return nil }
        let outW = Int(box.width), outH = Int(box.height)
        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        // Base image in identity CTM: source row box.minY maps to output buffer row 0.
        ctx.draw(base, in: CGRect(x: -box.minX, y: CGFloat(outH) + box.minY - fullH, width: fullW, height: fullH))
        // Top-left origin for all stroke coordinates in full-image pixel space.
        ctx.translateBy(x: 0, y: CGFloat(outH))
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -box.minX, y: -box.minY)

        draw(strokes, in: ctx, source: bounds.size)
        guard let image = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    /// Use the same pixel geometry for both the editor and the exported PNG.
    static func draw(_ strokes: [MarkupStroke], in ctx: CGContext, source: CGSize) {
        let scale = max(1, source.width / 390)
        let lineFont = NSFont.boldSystemFont(ofSize: max(12, 13 * scale))
        for stroke in strokes where stroke.tool != .crop {
            let nsColor = NSColor(stroke.color)
            let pts = stroke.points
            ctx.setStrokeColor(nsColor.cgColor)
            ctx.setFillColor(nsColor.cgColor)
            ctx.setLineWidth((stroke.tool == .arrow ? 3.5 : 3) * scale)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            switch stroke.tool {
            case .pen:
                guard let first = pts.first else { continue }
                ctx.beginPath()
                ctx.move(to: first)
                for p in pts.dropFirst() { ctx.addLine(to: p) }
                ctx.strokePath()
            case .arrow:
                guard pts.count >= 2 else { continue }
                drawArrow(ctx, from: pts[0], to: pts[1], head: 14 * scale)
            case .rect:
                guard pts.count >= 2 else { continue }
                ctx.stroke(CGRect(x: min(pts[0].x, pts[1].x), y: min(pts[0].y, pts[1].y),
                                  width: abs(pts[1].x - pts[0].x), height: abs(pts[1].y - pts[0].y)))
            case .text:
                guard var p = pts.first else { continue }
                let text = stroke.label as NSString
                let padX = 7 * scale, padY = 4 * scale
                let textSize = text.size(withAttributes: [.font: lineFont])
                p.x = max(padX, min(p.x, source.width - textSize.width - padX))
                p.y = max(padY, min(p.y, source.height - textSize.height - padY))
                let pill = CGRect(x: p.x - padX, y: p.y - padY,
                                  width: textSize.width + padX * 2, height: textSize.height + padY * 2)
                ctx.setFillColor(NSColor(calibratedWhite: stroke.color == .black ? 1 : 0.08, alpha: 0.88).cgColor)
                let bg = CGPath(roundedRect: pill, cornerWidth: 7 * scale, cornerHeight: 7 * scale, transform: nil)
                ctx.addPath(bg)
                ctx.fillPath()
                ctx.setFillColor(nsColor.cgColor)
                let nsctx = NSGraphicsContext(cgContext: ctx, flipped: true)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = nsctx
                text.draw(at: p, withAttributes: [.font: lineFont, .foregroundColor: nsColor])
                NSGraphicsContext.restoreGraphicsState()
            case .crop:
                break
            }
        }
    }

    private static func drawArrow(_ ctx: CGContext, from a: CGPoint, to b: CGPoint, head: CGFloat) {
        let angle = atan2(b.y - a.y, b.x - a.x)
        ctx.beginPath()
        ctx.move(to: a)
        ctx.addLine(to: b)
        ctx.move(to: b)
        ctx.addLine(to: CGPoint(x: b.x - head * cos(angle - 0.45), y: b.y - head * sin(angle - 0.45)))
        ctx.move(to: b)
        ctx.addLine(to: CGPoint(x: b.x - head * cos(angle + 0.45), y: b.y - head * sin(angle + 0.45)))
        ctx.strokePath()
    }
}

/// The edited screenshot belongs to a thread and device, even when another
/// device replaces its viewer. Only an explicit cancel or successful export
/// removes it from the window.
@MainActor @Observable
final class MobileMarkupDraft: Identifiable {
    enum Edit {
        case stroke
        case crop(CGRect?, invalid: Bool)
    }

    let id = UUID()
    let threadID: String
    let bitmap: CGImage?
    var tool = MarkupTool.crop
    var color = Color(red: 1, green: 0.23, blue: 0.19)
    var strokes: [MarkupStroke] = []
    var cropRect: CGRect?
    var invalidCrop = false
    var edits = [Edit]()
    var note = ""
    var textLabel = ""
    var busy = false
    var failed = false

    init(threadID: String, png: Data) {
        self.threadID = threadID
        bitmap = NSBitmapImageRep(data: png)?.cgImage
    }
}

struct MobileMarkup: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Bindable var edit: MobileMarkupDraft
    let cancel: () -> Void
    let save: (Data) -> Void

    @State private var draft: MarkupStroke?
    @GestureState private var drag: DragGesture.Value?
    @State private var colorsOpen = false

    private var bitmap: CGImage? { edit.bitmap }
    private var canExport: Bool { bitmap != nil && !edit.invalidCrop && !edit.busy && drag == nil }
    private static let swatchNames: [LocalizedStringKey] = [
        "devices.color.red", "devices.color.yellow", "devices.color.green", "devices.color.blue",
        "devices.color.violet", "devices.color.white", "devices.color.black"
    ]
    private static let swatches: [Color] = [
        Color(red: 1, green: 0.23, blue: 0.19), Color(red: 1, green: 0.84, blue: 0),
        Color(red: 0.2, green: 0.84, blue: 0.3), Color(red: 0.04, green: 0.52, blue: 1),
        Color(red: 0.75, green: 0.35, blue: 1), .white, .black,
    ]

    var body: some View {
        VStack(spacing: 0) {
            canvas.padding(10)
            Divider()
            VStack(spacing: 9) {
                HStack(spacing: 3) {
                    ForEach(MarkupTool.allCases, id: \.rawValue) { item in
                        ChromeButton(item.symbol, help: item.help, active: edit.tool == item) {
                            edit.tool = item; draft = nil
                        }.accessibilityIdentifier("device.markup.\(item.rawValue)")
                    }
                    Divider().frame(height: 16)
                    colorPicker
                    Spacer(minLength: 0)
                    ChromeButton("arrow.uturn.backward", help: "devices.undo") { undo() }
                        .disabled(edit.edits.isEmpty).accessibilityIdentifier("device.markup.undo")
                    if edit.cropRect != nil || edit.invalidCrop {
                        ChromeButton("xmark.circle", help: "devices.clearCrop") {
                            edit.edits.append(.crop(edit.cropRect, invalid: edit.invalidCrop))
                            edit.cropRect = nil; edit.invalidCrop = false; edit.tool = .pen
                        }.accessibilityIdentifier("device.markup.clearCrop")
                    }
                }
                if edit.tool == .text {
                    TextField("devices.textPlaceholder", text: $edit.textLabel)
                        .accessibilityIdentifier("device.markup.label")
                }
                TextField("capture.note", text: $edit.note).accessibilityIdentifier("device.markup.note")
                if edit.invalidCrop {
                    Text("capture.invalid").font(.caption).foregroundStyle(VeilTheme.warning)
                } else if edit.failed {
                    Text("capture.failed").font(.caption).foregroundStyle(VeilTheme.warning)
                }
                HStack(spacing: 8) {
                    Button("capture.cancel", action: cancel).keyboardShortcut(.cancelAction)
                    Spacer(minLength: 0)
                    if edit.busy { ProgressView().controlSize(.small) }
                    Button("devices.save") {
                        if let data = renderedPNG() { save(data) } else { edit.failed = true }
                    }.disabled(!canExport).accessibilityIdentifier("device.markup.save")
                    Button("devices.addToDraft") { Task { await attach() } }
                        .buttonStyle(.borderedProminent).disabled(!canExport)
                        .accessibilityIdentifier("device.markup.attach")
                }
            }
            .textFieldStyle(.roundedBorder)
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 12)
            .background(VeilTheme.background)
        }
        .background(VeilTheme.surface)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(edit.busy)
    }

    private var colorPicker: some View {
        Button { colorsOpen.toggle() } label: {
            Circle().fill(edit.color).overlay(Circle().stroke(.secondary.opacity(0.5), lineWidth: 0.75))
                .frame(width: 16, height: 16).frame(width: 28, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle()).help("devices.color").accessibilityLabel(Text("devices.color"))
        .accessibilityIdentifier("device.markup.color")
        .popover(isPresented: $colorsOpen) {
            HStack(spacing: 5) {
                ForEach(Array(Self.swatches.enumerated()), id: \.offset) { index, swatch in
                    Button { edit.color = swatch; colorsOpen = false } label: {
                        Circle().fill(swatch)
                            .overlay(Circle().stroke(.secondary.opacity(0.5), lineWidth: 0.75))
                            .frame(width: 17, height: 17).padding(3)
                            .overlay(Circle().stroke(edit.color == swatch ? Color.primary : .clear, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain).accessibilityLabel(Text(Self.swatchNames[index]))
                    .accessibilityAddTraits(edit.color == swatch ? .isSelected : [])
                }
            }.padding(12)
        }
    }

    private func undo() {
        guard let previousEdit = edit.edits.popLast() else { return }
        switch previousEdit {
        case .stroke: _ = edit.strokes.popLast()
        case let .crop(previous, invalid): edit.cropRect = previous; edit.invalidCrop = invalid
        }
        edit.failed = false
    }

    private var canvas: some View {
        GeometryReader { proxy in
            if let bitmap {
                let source = CGSize(width: CGFloat(bitmap.width), height: CGFloat(bitmap.height))
                let scale = min(proxy.size.width / source.width, proxy.size.height / source.height)
                let display = CGSize(width: source.width * scale, height: source.height * scale)
                let origin = CGPoint(x: (proxy.size.width - display.width) / 2, y: (proxy.size.height - display.height) / 2)
                let fitted = CGRect(origin: origin, size: display)
                ZStack(alignment: .topLeading) {
                    Image(decorative: bitmap, scale: 1).resizable()
                        .frame(width: display.width, height: display.height)
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    Canvas { context, _ in
                        guard scale > 0 else { return }
                        context.clip(to: Path(fitted))
                        context.withCGContext { cg in
                            cg.translateBy(x: origin.x, y: origin.y)
                            cg.scaleBy(x: scale, y: scale)
                            MarkupRenderer.draw(edit.strokes, in: cg, source: source)
                            if drag != nil, let draft { MarkupRenderer.draw([draft], in: cg, source: source) }
                        }
                    }.frame(width: proxy.size.width, height: proxy.size.height)
                    if let cropRect = displayedCrop(in: fitted, source: source) {
                        let box = CGRect(x: cropRect.minX * scale + origin.x, y: cropRect.minY * scale + origin.y,
                                         width: cropRect.width * scale, height: cropRect.height * scale)
                        Path { path in
                            path.addRect(CGRect(origin: origin, size: display))
                            path.addRect(box)
                        }.fill(.black.opacity(0.42), style: FillStyle(eoFill: true)).allowsHitTesting(false)
                        Rectangle().stroke(.white, lineWidth: 1.5).frame(width: box.width, height: box.height)
                            .position(x: box.midX, y: box.midY).allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($drag) { value, state, _ in state = value }
                    .onChanged { value in
                        guard edit.tool != .crop, edit.tool != .text else { return }
                        draft = stroke(value, in: fitted, source: source, scale: scale)
                    }
                    .onEnded { value in
                        defer { draft = nil }
                        edit.failed = false
                        // Coalesced mouse events may skip the last drag sample.
                        // Commit the mouse-up location, including a reversed drag.
                        if edit.tool == .crop {
                            edit.edits.append(.crop(edit.cropRect, invalid: edit.invalidCrop))
                            edit.cropRect = CaptureRegion.pixels(from: value.startLocation, to: value.location,
                                                            fitted: fitted, source: source)
                            edit.invalidCrop = edit.cropRect == nil
                        } else if let item = stroke(value, in: fitted, source: source, scale: scale) {
                            edit.edits.append(.stroke)
                            edit.strokes.append(item)
                        }
                    })
                .accessibilityLabel(Text("devices.annotateTitle")).accessibilityIdentifier("device.markup.canvas")
            } else {
                Text("capture.failed").foregroundStyle(.orange)
            }
        }
    }

    private func toSource(_ p: CGPoint, origin: CGPoint, scale: CGFloat, source: CGSize) -> CGPoint {
        CGPoint(x: max(0, min(source.width, (p.x - origin.x) / scale)),
                y: max(0, min(source.height, (p.y - origin.y) / scale)))
    }

    private func displayedCrop(in fitted: CGRect, source: CGSize) -> CGRect? {
        guard edit.tool == .crop, let drag else { return edit.cropRect }
        return CaptureRegion.pixels(from: drag.startLocation, to: drag.location, fitted: fitted, source: source)
    }

    private func stroke(_ value: DragGesture.Value, in fitted: CGRect, source: CGSize, scale: CGFloat) -> MarkupStroke? {
        guard scale > 0, fitted.contains(value.startLocation) else { return nil }
        let start = toSource(value.startLocation, origin: fitted.origin, scale: scale, source: source)
        let end = toSource(value.location, origin: fitted.origin, scale: scale, source: source)
        switch edit.tool {
        case .pen:
            var item = draft?.points.first == start ? draft : nil
            if item == nil { item = MarkupStroke(tool: .pen, color: edit.color, points: [start]) }
            item?.points.append(end)
            return item
        case .arrow, .rect:
            guard hypot(start.x - end.x, start.y - end.y) * scale >= 2 else { return nil }
            return MarkupStroke(tool: edit.tool, color: edit.color, points: [start, end])
        case .text:
            guard hypot(value.translation.width, value.translation.height) < 5 else { return nil }
            let text = edit.textLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            return MarkupStroke(tool: .text, color: edit.color, points: [start],
                                label: text.isEmpty ? String(localized: "devices.defaultNoteText") : text)
        case .crop:
            return nil
        }
    }

    private func renderedPNG() -> Data? {
        guard canExport, let bitmap else { return nil }
        return MarkupRenderer.png(base: bitmap, crop: edit.cropRect, strokes: edit.strokes)
    }

    private func attach() async {
        guard !edit.busy, let data = renderedPNG() else { edit.failed = true; return }
        edit.busy = true
        defer { edit.busy = false }
        let fileName = "device-\(edit.id.uuidString.prefix(8)).png"
        guard let attachment = await host.uploadBlob(name: fileName, mediaType: "image/png", data: data) else {
            edit.failed = true
            return
        }
        let draft = host.draft(for: edit.threadID)
        var item = DraftAttachment(name: fileName, isImage: true, attachment: attachment)
        item.previewPNG = data
        item.thumbnailPNG = await DraftAttachment.thumbnail(from: data)
        draft.attachments.append(item)
        let comment = edit.note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !comment.isEmpty { draft.text += (draft.text.isEmpty ? "" : "\n") + comment }
        cancel()
        if window.selectedThread != edit.threadID { window.go(.thread(edit.threadID)) }
        window.revealConversation()
        window.nsWindow?.makeKeyAndOrderFront(nil)
        window.focusComposer()
    }
}
