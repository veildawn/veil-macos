import SwiftUI

/// The 36 pt rail buttons share a 20 pt drawing area.
enum RailIcon {
    case home, threads, chats, members, board, scheduled, agents, usage, library(AgentLibrarySection), settings

    @MainActor func view(selected: Bool = false) -> some View {
        drawing.view(selected).frame(width: 20, height: 20)
    }

    private var drawing: RailDrawing {
        switch self {
        case .home: .home
        case .threads: .threads
        case .chats: .chats
        case .members: .members
        case .board: .board
        case .scheduled: .scheduled
        case .agents: .robot
        case .usage: .usage
        case .library(.skills): .skills
        case .library(.mcp): .mcp
        case .settings: .settings
        }
    }
}

/// Compact variants of wide or dense marks. Build the paths once and keep
/// their outer edges fixed when switching between outline and fill.
private struct RailDrawing {
    let outline: Path
    let filled: Path

    func view(_ selected: Bool) -> some View {
        (selected ? filled : outline).fill(style: FillStyle(eoFill: true))
    }

    private static func stroke(_ path: Path, width: CGFloat = 1.5) -> Path {
        path.strokedPath(StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
    }

    static let home: Self = {
        var house = Path()
        house.addLines([.init(x: 3, y: 8), .init(x: 10, y: 1.75), .init(x: 17, y: 8),
                        .init(x: 17, y: 18), .init(x: 12, y: 18), .init(x: 12, y: 12),
                        .init(x: 8, y: 12), .init(x: 8, y: 18), .init(x: 3, y: 18)])
        house.closeSubpath()
        var roof = Path()
        roof.addLines([.init(x: 1, y: 9.75), .init(x: 10, y: 1.75), .init(x: 19, y: 9.75)])
        let outline = stroke(house).union(stroke(roof))
        return Self(outline: outline, filled: house.union(outline))
    }()

    static let threads: Self = {
        var sheet = Path()
        sheet.addLines([.init(x: 1, y: 6), .init(x: 10, y: 1.5), .init(x: 19, y: 6), .init(x: 10, y: 10.5)])
        sheet.closeSubpath()
        var layers = Path()
        for y: CGFloat in [10, 14] {
            layers.addLines([.init(x: 1, y: y), .init(x: 10, y: y + 4.5), .init(x: 19, y: y)])
        }
        let outline = stroke(sheet).union(stroke(layers))
        return Self(outline: outline, filled: sheet.union(outline))
    }()

    static let chats: Self = {
        var front = Path()
        front.move(to: .init(x: 3, y: 11))
        front.addCurve(to: .init(x: 7, y: 2.5), control1: .init(x: -1, y: 8.5), control2: .init(x: 1, y: 2.5))
        front.addCurve(to: .init(x: 7, y: 12), control1: .init(x: 15, y: 2.5), control2: .init(x: 15, y: 12))
        front.addLine(to: .init(x: 3, y: 14))
        front.closeSubpath()
        var back = Path()
        back.move(to: .init(x: 8, y: 14.5))
        back.addQuadCurve(to: .init(x: 14, y: 16), control: .init(x: 10, y: 16.75))
        back.addLine(to: .init(x: 17.5, y: 18))
        back.addLine(to: .init(x: 17, y: 14.75))
        back.addQuadCurve(to: .init(x: 15.5, y: 7.25), control: .init(x: 21.5, y: 10))
        let outline = stroke(front).union(stroke(back))
        back.addQuadCurve(to: .init(x: 8, y: 14.5), control: .init(x: 15, y: 13))
        return Self(outline: outline, filled: front.union(back).union(outline))
    }()

    static let scheduled: Self = {
        let face = Path(ellipseIn: CGRect(x: 3, y: 3.5, width: 14, height: 14))
        var bells = Path()
        bells.addLines([.init(x: 1.5, y: 4.5), .init(x: 5, y: 1.5)])
        bells.addLines([.init(x: 15, y: 1.5), .init(x: 18.5, y: 4.5)])
        bells.addLines([.init(x: 5.5, y: 16), .init(x: 4, y: 18.5)])
        bells.addLines([.init(x: 14.5, y: 16), .init(x: 16, y: 18.5)])
        var hands = Path()
        hands.addLines([.init(x: 10, y: 6.5), .init(x: 10, y: 10.5), .init(x: 13, y: 12)])
        let rim = stroke(face).union(stroke(bells))
        return Self(outline: rim.union(stroke(hands)), filled: face.union(rim).subtracting(stroke(hands)))
    }()

    static let skills: Self = {
        var piece = Path(roundedRect: CGRect(x: 2, y: 5, width: 13, height: 13), cornerRadius: 1.5)
        piece = piece.union(Path(ellipseIn: CGRect(x: 6, y: 1, width: 5, height: 5)))
        piece = piece.union(Path(ellipseIn: CGRect(x: 14, y: 9, width: 5, height: 5)))
        piece = piece.subtracting(Path(ellipseIn: CGRect(x: 6, y: 14.5, width: 5, height: 5)))
        let outline = stroke(piece)
        return Self(outline: outline, filled: piece.union(outline))
    }()

    static let settings: Self = {
        var gear = Path()
        for tooth in 0..<8 {
            for (offset, radius) in [(-0.35, 7.0), (-0.2, 9.0), (0.2, 9.0), (0.35, 7.0)] {
                let angle = (Double(tooth) + offset) * Double.pi / 4
                let point = CGPoint(x: 10 + radius * cos(angle), y: 10 + radius * sin(angle))
                if gear.isEmpty { gear.move(to: point) } else { gear.addLine(to: point) }
            }
        }
        gear.closeSubpath()
        let hub = Path(ellipseIn: CGRect(x: 7, y: 7, width: 6, height: 6))
        let edge = stroke(gear, width: 1.35)
        return Self(outline: edge.union(stroke(hub)), filled: gear.union(edge).subtracting(hub))
    }()

    static let board = tiles([
        CGRect(x: 1, y: 2, width: 8.5, height: 7),
        CGRect(x: 1, y: 11, width: 8.5, height: 7),
        CGRect(x: 11.5, y: 2, width: 7.5, height: 16),
    ], radius: 2, stroke: 1.35)

    static let usage = tiles([
        CGRect(x: 0.5, y: 9, width: 5, height: 9),
        CGRect(x: 7, y: 5.5, width: 5, height: 12.5),
        CGRect(x: 13.5, y: 1, width: 5, height: 17),
    ], radius: 1.8, stroke: 1.3)

    private static func tiles(_ rects: [CGRect], radius: CGFloat, stroke: CGFloat) -> Self {
        var filled = Path()
        var outline = Path()
        for rect in rects {
            let tile = Path(roundedRect: rect, cornerRadius: radius)
            filled.addPath(tile)
            outline.addPath(tile)
            outline.addPath(Path(roundedRect: rect.insetBy(dx: stroke, dy: stroke), cornerRadius: radius - stroke))
        }
        return Self(outline: outline, filled: filled)
    }

    static let members: Self = {
        var people = Path()
        people.addEllipse(in: CGRect(x: 10.25, y: 2.25, width: 5.5, height: 5.5))
        people.addEllipse(in: CGRect(x: 2.75, y: 4, width: 4.5, height: 4.5))
        people.move(to: CGPoint(x: 8.5, y: 17.25))
        people.addQuadCurve(to: CGPoint(x: 7, y: 15.75), control: CGPoint(x: 6.75, y: 17.25))
        people.addCurve(to: CGPoint(x: 19, y: 15.75), control1: CGPoint(x: 8, y: 9.25), control2: CGPoint(x: 18, y: 9.25))
        people.addQuadCurve(to: CGPoint(x: 17.5, y: 17.25), control: CGPoint(x: 19.25, y: 17.25))
        people.closeSubpath()

        // Leave a gap between the back shoulder and the front silhouette.
        people.move(to: CGPoint(x: 4, y: 17.25))
        people.addLine(to: CGPoint(x: 2.5, y: 17.25))
        people.addQuadCurve(to: CGPoint(x: 1, y: 15.75), control: CGPoint(x: 0.75, y: 17.25))
        people.addQuadCurve(to: CGPoint(x: 6, y: 12), control: CGPoint(x: 1.75, y: 11.5))
        let outline = people.strokedPath(StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))
        people.addQuadCurve(to: CGPoint(x: 4.5, y: 17.25), control: CGPoint(x: 4, y: 14.5))
        people.closeSubpath()
        return Self(outline: outline, filled: people.union(outline))
    }()

    static let robot: Self = {
        var face = Path(roundedRect: CGRect(x: 2, y: 4.5, width: 16, height: 13.5), cornerRadius: 3.8)
        face.addEllipse(in: CGRect(x: 8.5, y: 0, width: 3, height: 3))
        face.addRect(CGRect(x: 9.25, y: 3, width: 1.5, height: 1.5))
        for x in [0.0, 18.0] {
            face.addPath(Path(roundedRect: CGRect(x: x, y: 9, width: 2, height: 4.5), cornerRadius: 0.75))
        }
        for x in [5.75, 11.75] {
            face.addEllipse(in: CGRect(x: x, y: 9, width: 2.5, height: 2.5))
        }
        face.addPath(Path(roundedRect: CGRect(x: 7.5, y: 13, width: 5, height: 1.4), cornerRadius: 0.7))
        var outline = face
        outline.addPath(Path(roundedRect: CGRect(x: 3.5, y: 6, width: 13, height: 10.5), cornerRadius: 2.4))
        return Self(outline: outline, filled: face)
    }()

    static let mcp: Self = {
        let centers = [CGPoint(x: 10, y: 3.25), CGPoint(x: 3, y: 15.25), CGPoint(x: 17, y: 15.25)]
        var links = Path()
        links.addLines(centers)
        links.closeSubpath()
        var nodes = Path()
        var holes = Path()
        for center in centers {
            let node = CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6)
            nodes.addEllipse(in: node)
            holes.addEllipse(in: node.insetBy(dx: 1.5, dy: 1.5))
        }
        var outline = links.strokedPath(StrokeStyle(lineWidth: 1.6)).union(nodes)
        outline.addPath(holes)
        let filled = links.strokedPath(StrokeStyle(lineWidth: 2.6)).union(nodes)
        return Self(outline: outline, filled: filled)
    }()
}
