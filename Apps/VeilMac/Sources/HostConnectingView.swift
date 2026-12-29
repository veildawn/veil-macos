import SwiftUI

struct HostConnectingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 14) {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
                let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) / 2
                StartupMark(phase: reduceMotion ? 0 : phase)
            }
            .accessibilityHidden(true)
            Text("host.connecting")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct StartupMark: View {
    let phase: Double

    var body: some View {
        let mark = Image(nsImage: NSImage(named: "StartupMark") ?? NSApp.applicationIconImage)
            .resizable()
            .scaledToFit()
        mark.overlay {
            LinearGradient(colors: [.clear, .white.opacity(0.65), .clear],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: 34, height: 110)
                .rotationEffect(.degrees(20))
                .offset(x: -80 + 160 * phase)
                .frame(width: 80, height: 80)
                .mask(mark)
        }
        .frame(width: 80, height: 80)
    }
}
