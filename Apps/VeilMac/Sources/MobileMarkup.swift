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
        case .text: "textformat"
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

    func shifted(by offset: CGSize) -> MarkupStroke {
        var copy = self
        copy.points = points.map { CGPoint(x: $0.x + offset.width, y: $0.y + offset.height) }
        return copy
    }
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

        let scale = max(1, fullW / 390)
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
                guard let p = pts.first else { continue }
                let text = (stroke.label.isEmpty ? "Note" : stroke.label) as NSString
                let padX = 7 * scale, padY = 4 * scale
                let textSize = text.size(withAttributes: [.font: lineFont])
                let pill = CGRect(x: p.x - padX, y: p.y - padY,
                                  width: textSize.width + padX * 2, height: textSize.height + padY * 2)
                ctx.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 0.82).cgColor)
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
        guard let image = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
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

/// Inline freeze-frame markup. The preview keeps refreshing underneath only
/// after this editor is closed or dismissed.
struct MobileMarkup: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let capture: SurfaceCapture
    let name: String
    let cancel: () -> Void
    let save: (Data) -> Void

    private let bitmap: CGImage?
    @State private var tool = MarkupTool.crop
    @State private var color = Color(red: 1, green: 0.23, blue: 0.19)
    @State private var strokes: [MarkupStroke] = []
    @State private var draft: MarkupStroke?
    @State private var cropRect: CGRect?
    @State private var note = ""
    @State private var textLabel = ""
    @State private var busy = false
    @State private var failed = false

    private static let swatches: [Color] = [
        Color(red: 1, green: 0.23, blue: 0.19), Color(red: 1, green: 0.84, blue: 0),
        Color(red: 0.2, green: 0.84, blue: 0.3), Color(red: 0.04, green: 0.52, blue: 1),
        Color(red: 0.75, green: 0.35, blue: 1), .white, .black,
    ]

    init(capture: SurfaceCapture, name: String, cancel: @escaping () -> Void, save: @escaping (Data) -> Void) {
        self.capture = capture
        self.name = name
        self.cancel = cancel
        self.save = save
        bitmap = NSBitmapImageRep(data: capture.png)?.cgImage
    }

    var body: some View {
        VStack(spacing: 0) {
            canvas
            Divider()
            VStack(spacing: 7) {
                HStack(spacing: 4) {
                    ForEach(MarkupTool.allCases, id: \.rawValue) { item in
                        ChromeButton(item.symbol, help: item.help, active: tool == item) {
                            tool = item; draft = nil
                        }
                    }
                    Divider().frame(height: 16)
                    ForEach(Array(Self.swatches.enumerated()), id: \.offset) { _, swatch in
                        Button { color = swatch } label: {
                            Circle().fill(swatch).frame(width: 13, height: 13)
                                .overlay(Circle().stroke(Color.primary.opacity(0.25), lineWidth: color == swatch ? 2 : 0.5))
                        }.buttonStyle(.plain).frame(width: 19, height: 22)
                    }
                    Spacer(minLength: 0)
                    ChromeButton("arrow.uturn.backward", help: "devices.undo") { undo() }.disabled(strokes.isEmpty)
                    if cropRect != nil {
                        ChromeButton("xmark.circle", help: "devices.clearCrop") { cropRect = nil; tool = .pen }
                    }
                }
                HStack(spacing: 6) {
                    TextField("capture.note", text: $note).textFieldStyle(.roundedBorder)
                    Button("capture.cancel", action: cancel).keyboardShortcut(.cancelAction)
                    Button("devices.save") {
                        if let data = renderedPNG() { cancel(); save(data) } else { failed = true }
                    }.disabled(bitmap == nil)
                    Button("devices.addToDraft") { Task { await attach() } }
                        .buttonStyle(.borderedProminent).disabled(bitmap == nil || busy)
                }
                if tool == .text {
                    TextField("devices.textPlaceholder", text: $textLabel).textFieldStyle(.roundedBorder)
                }
                if busy { ProgressView("mobile.connecting").controlSize(.small) }
                if failed { Text("capture.failed").font(.caption).foregroundStyle(.orange) }
            }
            .padding(10)
            .background(.background)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(busy)
    }

    private func undo() {
        if tool == .crop, cropRect != nil { cropRect = nil }
        else if !strokes.isEmpty { strokes.removeLast() }
    }

    private var canvas: some View {
        GeometryReader { proxy in
            if let bitmap {
                let source = CGSize(width: CGFloat(bitmap.width), height: CGFloat(bitmap.height))
                let scale = min(proxy.size.width / source.width, proxy.size.height / source.height)
                let display = CGSize(width: source.width * scale, height: source.height * scale)
                let origin = CGPoint(x: (proxy.size.width - display.width) / 2, y: (proxy.size.height - display.height) / 2)
                ZStack(alignment: .topLeading) {
                    Image(decorative: bitmap, scale: 1).resizable()
                        .frame(width: display.width, height: display.height)
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    Canvas { context, _ in
                        let offset = CGSize(width: origin.x, height: origin.y)
                        for stroke in strokes + (draft.map { [$0] } ?? []) {
                            draw(stroke, into: &context, scale: scale, offset: offset)
                        }
                    }.frame(width: proxy.size.width, height: proxy.size.height)
                    if let cropRect {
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
                    .onChanged { value in
                        let s = toSource(value.startLocation, origin: origin, scale: scale, source: source)
                        let e = toSource(value.location, origin: origin, scale: scale, source: source)
                        switch tool {
                        case .crop:
                            draft = nil
                            cropRect = CaptureRegion.pixels(from: value.startLocation, to: value.location,
                                                            display: display, source: source)
                        case .pen:
                            var item = draft ?? MarkupStroke(tool: .pen, color: color, points: [s])
                            if !item.points.isEmpty { item.points.append(e) }
                            draft = item
                        case .arrow, .rect:
                            draft = MarkupStroke(tool: tool, color: color, points: [s, e])
                        case .text:
                            break
                        }
                    }
                    .onEnded { value in
                        let s = toSource(value.startLocation, origin: origin, scale: scale, source: source)
                        if tool == .text, hypot(value.translation.width, value.translation.height) < 5 {
                            strokes.append(MarkupStroke(tool: .text, color: color, points: [s],
                                                        label: textLabel.isEmpty ? String(localized: "devices.defaultNoteText") : textLabel))
                        }
                        if let draft, draft.points.count >= 2 { strokes.append(draft) }
                        draft = nil
                    })
                .accessibilityLabel(Text("devices.annotateTitle"))
            } else {
                Text("capture.failed").foregroundStyle(.orange)
            }
        }
        .background(Color.black.opacity(0.16))
    }

    private func toSource(_ p: CGPoint, origin: CGPoint, scale: CGFloat, source: CGSize) -> CGPoint {
        CGPoint(x: max(0, min(source.width, (p.x - origin.x) / scale)),
                y: max(0, min(source.height, (p.y - origin.y) / scale)))
    }

    private func draw(_ stroke: MarkupStroke, into context: inout GraphicsContext, scale: CGFloat, offset: CGSize) {
        let pts = stroke.points.map { CGPoint(x: $0.x * scale + offset.width, y: $0.y * scale + offset.height) }
        switch stroke.tool {
        case .pen:
            guard let first = pts.first else { return }
            var path = Path(); path.move(to: first)
            for p in pts.dropFirst() { path.addLine(to: p) }
            context.stroke(path, with: .color(stroke.color), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        case .arrow:
            guard pts.count >= 2 else { return }
            var path = Path(); path.move(to: pts[0]); path.addLine(to: pts[1])
            let angle = atan2(pts[1].y - pts[0].y, pts[1].x - pts[0].x)
            for delta in [-0.45, 0.45] {
                path.move(to: pts[1])
                path.addLine(to: CGPoint(x: pts[1].x - 13 * cos(angle + delta), y: pts[1].y - 13 * sin(angle + delta)))
            }
            context.stroke(path, with: .color(stroke.color), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        case .rect:
            guard pts.count >= 2 else { return }
            let rect = CGRect(x: min(pts[0].x, pts[1].x), y: min(pts[0].y, pts[1].y),
                              width: abs(pts[1].x - pts[0].x), height: abs(pts[1].y - pts[0].y))
            context.stroke(Path(rect), with: .color(stroke.color), lineWidth: 3)
        case .text:
            guard let p = pts.first else { return }
            let label = Text(stroke.label).font(.system(size: 13, weight: .bold))
            let w = CGFloat(stroke.label.count) * 13.5 + 14, h: CGFloat = 24
            let pill = Path(roundedRect: CGRect(x: p.x - 7, y: p.y - 3, width: w, height: h), cornerRadius: 7)
            context.fill(pill, with: .color(Color(white: 0.08).opacity(0.82)))
            context.draw(label.foregroundStyle(stroke.color), at: p, anchor: .topLeading)
        case .crop:
            break
        }
    }

    private func renderedPNG() -> Data? {
        guard let bitmap else { return nil }
        return MarkupRenderer.png(base: bitmap, crop: cropRect, strokes: strokes)
    }

    private func attach() async {
        guard !busy, let data = renderedPNG() else { failed = true; return }
        busy = true
        defer { busy = false }
        let fileName = "device-\(capture.id.uuidString.prefix(8)).png"
        guard let attachment = await host.uploadBlob(name: fileName, mediaType: "image/png", data: data) else {
            failed = true
            return
        }
        let draft = host.draft(for: capture.threadID)
        var item = DraftAttachment(name: fileName, isImage: true, attachment: attachment)
        item.previewPNG = data
        item.thumbnailPNG = await DraftAttachment.thumbnail(from: data)
        draft.attachments.append(item)
        let comment = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !comment.isEmpty { draft.text += (draft.text.isEmpty ? "" : "\n") + comment }
        cancel()
        if window.selectedThread != capture.threadID { window.go(.thread(capture.threadID)) }
        window.revealConversation()
        window.nsWindow?.makeKeyAndOrderFront(nil)
        window.focusComposer()
    }
}
