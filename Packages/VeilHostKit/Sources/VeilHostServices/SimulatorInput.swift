import CVeilSimulator
import Foundation
import VeilEngine
import VeilProtocol

/// Input is always relative to the pixels of the exact display we captured.
/// A stationary swipe is a hold. No screen scale, Mac coordinates or
/// foreground Simulator window are involved.
enum SimulatorInput: Sendable {
    struct Point: Sendable, Equatable {
        let x, y: Double
    }

    struct Key: Sendable, Equatable {
        let usage: UInt32
        var modifier: UInt32 = 0

        // USB HID keyboard page, US layout. Reject an entire string before
        // typing any prefix if it cannot be represented by these keys.
        private static let ascii: [UInt8: Key] = {
            var table = [UInt8: Key]()
            func add(_ text: String, _ first: UInt32, shift: Bool = false) {
                for (offset, byte) in text.utf8.enumerated() {
                    table[byte] = Key(usage: first + UInt32(offset), modifier: shift ? 0xe1 : 0)
                }
            }
            add("abcdefghijklmnopqrstuvwxyz1234567890", 4)
            add("ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()", 4, shift: true)
            add(" -=[]\\", 44)
            add("_+{}|", 45, shift: true)
            add(";'`,./", 51)
            add(":\"~<>?", 51, shift: true)
            return table
        }()

        static func text(_ value: String) throws -> [Key] {
            let invalid = DomainError(VPErrorCode.invalidArgument)
            guard !value.isEmpty, value.utf8.count <= 512 else { throw invalid }
            return try value.utf8.map {
                guard let key = ascii[$0] else { throw invalid }
                return key
            }
        }
    }

    case contact(Point, Point, Int)
    case keys([Key])
    case home

    static func handles(_ operation: VPMobileOperation) -> Bool {
        [.tap, .swipe, .text, .home, .hardwareKey, .pasteText].contains(operation)
    }

    init(_ input: VPMobileAction, width: UInt32, height: UInt32) throws {
        let invalid = DomainError(VPErrorCode.invalidArgument)
        func point(_ x: UInt32, _ y: UInt32) throws -> Point {
            guard x < width, y < height else { throw invalid }
            return Point(x: (Double(x) + 0.5) / Double(width), y: (Double(y) + 0.5) / Double(height))
        }
        switch input.operation {
        case .tap:
            let start = try point(input.x, input.y)
            self = .contact(start, start, 42)
        case .swipe:
            guard (50...3000).contains(input.durationMs) else { throw invalid }
            self = try .contact(point(input.x, input.y), point(input.endX, input.endY), Int(input.durationMs))
        case .home:
            self = .home
        case .hardwareKey:
            let codes: [String: UInt32] = ["enter": 40, "escape": 41, "delete": 42, "tab": 43,
                                            "right": 79, "left": 80, "down": 81, "up": 82]
            guard let code = codes[input.argument] else { throw invalid }
            self = .keys([Key(usage: code)])
        case .text:
            self = try .keys(Key.text(input.argument))
        case .pasteText:
            // The viewer has explicitly written text to this simulator's pasteboard.
            self = .keys([Key(usage: 25, modifier: 0xe3)])
        default:
            throw invalid
        }
    }

    func send(to hid: VLSimulatorHID) async throws {
        let failed = DomainError(VPErrorCode.mobileActionFailed)
        try Task.checkCancellation()
        switch self {
        case let .contact(start, end, duration):
            let clock = ContinuousClock()
            let began = clock.now
            var point = start
            guard hid.touch(x: point.x, y: point.y, phase: 1) else { throw failed }
            do {
                let steps = start == end ? 1 : max(2, duration / 18)
                for step in 1...steps {
                    try await clock.sleep(until: began + .milliseconds(duration * step / steps))
                    try Task.checkCancellation()
                    let t = Double(step) / Double(steps)
                    point = Point(x: start.x + t * (end.x - start.x), y: start.y + t * (end.y - start.y))
                    if step < steps, !hid.touch(x: point.x, y: point.y, phase: 6) { throw failed }
                }
            } catch {
                _ = hid.touch(x: point.x, y: point.y, phase: 2)
                throw error
            }
            guard hid.touch(x: end.x, y: end.y, phase: 2) else { throw failed }
        case let .keys(keys):
            for key in keys {
                try Task.checkCancellation()
                let modifier = key.modifier
                if modifier != 0, !hid.key(modifier, down: true) { throw failed }
                let down = hid.key(key.usage, down: true)
                let up = hid.key(key.usage, down: false)
                let released = modifier == 0 || hid.key(modifier, down: false)
                guard down && up && released else { throw failed }
                if keys.count > 1 { try await Task.sleep(for: .milliseconds(5)) }
            }
        case .home:
            guard hid.homeDown(true) else { throw failed }
            try? await Task.sleep(for: .milliseconds(42))
            guard hid.homeDown(false) else { throw failed }
        }
    }
}
