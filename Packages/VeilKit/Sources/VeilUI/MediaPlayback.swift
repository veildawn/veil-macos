import AVKit
import SwiftUI

func mediaTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < 1e9 else { return "–:––" }
    let time = Int(seconds)
    return time >= 3600 ? String(format: "%d:%02d:%02d", time / 3600, time / 60 % 60, time % 60)
        : String(format: "%d:%02d", time / 60, time % 60)
}

public struct NativeMoviePlayer: NSViewRepresentable {
    let player: AVPlayer
    public init(player: AVPlayer) { self.player = player }

    public func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.player = player
        return view
    }

    public func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    public static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

public struct AudioFilePreview: View {
    let url: URL
    @State private var info: MediaInspection?
    @State private var player: AVPlayer?
    public init(url: URL) { self.url = url }
    public var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "waveform").font(.system(size: 46)).foregroundStyle(VeilTheme.accent)
            Text(verbatim: url.lastPathComponent).font(.headline)
            if case let .audio(peaks, duration, _) = info {
                MediaAudio(url: url, peaks: peaks, duration: duration, player: $player)
            } else if info != nil {
                Text("media.unavailable", bundle: .module)
            } else { ProgressView() }
        }
        .padding(24)
        .task {
            info = await Task.detached { [url] in await MediaInspection.read(url, kind: .audio, page: 0) }.value
        }
        .onDisappear { player?.pause() }
    }
}

struct MediaMovie: View {
    let url: URL
    let poster: CGImage?
    let duration: Double
    @Binding var player: AVPlayer?

    var body: some View {
        let ratio = poster.map { CGFloat($0.width) / CGFloat($0.height) } ?? 16 / 9
        Color.black.aspectRatio(max(ratio, 520.0 / 360), contentMode: .fit)
            .overlay {
                if let player {
                    NativeMoviePlayer(player: player)
                } else {
                    Button {
                        let movie = AVPlayer(url: url)
                        player = movie
                        movie.play()
                    } label: {
                        ZStack {
                            if let poster {
                                Image(decorative: poster, scale: 2).resizable().scaledToFit()
                            }
                            Image(systemName: "play.fill")
                                .font(.system(size: 20)).padding(.leading, 3).frame(width: 50, height: 50)
                                .background(.black.opacity(0.48), in: Circle())
                                .overlay(Circle().stroke(.white.opacity(0.4)))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .overlay(alignment: .bottomTrailing) {
                            Text(verbatim: mediaTime(duration)).font(.system(size: 12, weight: .medium).monospacedDigit())
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 5)).padding(10)
                        }
                    }
                    .buttonStyle(.plain).foregroundStyle(.white)
                    .accessibilityLabel(Text("media.play", bundle: .module))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct MediaAudio: View {
    let url: URL
    let peaks: [Float]
    let duration: Double
    @Binding var player: AVPlayer?
    @State private var elapsed = 0.0
    @State private var rate: Float = 1
    @State private var playing = false
    @State private var dragging = false

    var body: some View {
        HStack(spacing: 12) {
            Button { toggle() } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    .padding(.leading, playing ? 0 : 2).frame(width: 38, height: 38)
                    .background(VeilTheme.accent, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(playing ? "media.pause" : "media.play", bundle: .module))
            VStack(spacing: 4) {
                waveform
                HStack {
                    Text(verbatim: mediaTime(elapsed))
                    Spacer()
                    Text(verbatim: mediaTime(duration))
                }
                .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
            Menu {
                ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { value in
                    Button {
                        rate = value
                        if playing { player?.rate = value }
                    } label: {
                        Text(verbatim: String(format: "%g×", value))
                    }
                }
            } label: {
                Text(verbatim: String(format: "%g×", rate))
                    .font(.system(size: 12, weight: .medium)).frame(minWidth: 34)
                    .padding(.horizontal, 4).padding(.vertical, 5)
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(Text("media.speed", bundle: .module))
        }
        .padding(.horizontal, 14).padding(.bottom, 14)
        .task(id: playing) {
            guard playing, let player else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                if !dragging { elapsed = max(0, min(duration, player.currentTime().seconds)) }
                if player.timeControlStatus == .paused {
                    playing = false
                    break
                }
            }
        }
        .onDisappear { playing = false }
    }

    private var waveform: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            Canvas { context, size in
                let bars = max(1, Int(width / 4))
                let progress = elapsed / duration
                for index in 0..<bars {
                    let peak = peaks.isEmpty ? 0 : CGFloat(peaks[index * peaks.count / bars])
                    let h = max(3, peak * size.height)
                    let x = CGFloat(index) * width / CGFloat(bars)
                    let rect = CGRect(x: x, y: (size.height - h) / 2, width: 2.5, height: h)
                    let tint = x < progress * width ? VeilTheme.accent : VeilTheme.primaryText.opacity(0.38)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1.25), with: .color(tint))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    dragging = true
                    elapsed = duration * min(1, max(0, value.location.x / width))
                }
                .onEnded { _ in
                    dragging = false
                    seek(elapsed)
                })
        }
        .frame(height: 34)
        .accessibilityElement()
        .accessibilityLabel(Text("media.position", bundle: .module))
        .accessibilityValue(Text(verbatim: mediaTime(elapsed)))
        .accessibilityAdjustableAction { direction in seek(elapsed + (direction == .increment ? 5 : -5)) }
    }

    private func seek(_ seconds: Double) {
        elapsed = min(duration, max(0, seconds))
        player?.seek(to: CMTime(seconds: elapsed, preferredTimescale: 600))
    }

    private func toggle() {
        if playing {
            player?.pause()
            playing = false
        } else {
            if player == nil { player = AVPlayer(url: url) }
            seek(elapsed >= duration - 0.05 ? 0 : elapsed)
            player?.rate = rate
            playing = true
        }
    }
}
