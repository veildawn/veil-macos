import AVKit
import Combine
import QuickLook
import SwiftUI

func mediaTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < 1e9 else { return "–:––" }
    let time = Int(seconds)
    return time >= 3600 ? String(format: "%d:%02d:%02d", time / 3600, time / 60 % 60, time % 60)
        : String(format: "%d:%02d", time / 60, time % 60)
}

/// Players are owned by their views. Switching windows or media types must
/// still pause the previous item, without retaining offscreen timeline rows.
@MainActor enum MediaPlayback {
    fileprivate static let started = PassthroughSubject<Void, Never>()
    private static weak var current: AVPlayer?

    static func play(_ player: AVPlayer, at rate: Float) {
        if current !== player {
            pauseCurrent()
            current = player
        }
        started.send()
        player.rate = rate
    }

    static func pauseCurrent() {
        current?.pause()
        current = nil
    }

    static func updateSpeed(_ rate: Float, for player: AVPlayer?) {
        guard let player, current === player, player.timeControlStatus != .paused else { return }
        player.rate = rate
    }
}

public extension View {
    /// Quick Look owns its own player, so close a media preview when playback
    /// starts elsewhere. Static previews can remain open.
    func mediaQuickLookPreview(_ selection: Binding<URL?>) -> some View {
        quickLookPreview(selection)
            .onChange(of: selection.wrappedValue) { _, url in
                if let url, FileReaderKind(url.path) == .media { MediaPlayback.pauseCurrent() }
            }
            .onReceive(MediaPlayback.started) {
                if let url = selection.wrappedValue, FileReaderKind(url.path) == .media {
                    selection.wrappedValue = nil
                }
            }
    }
}

public struct NativeMoviePlayer: NSViewRepresentable {
    let player: AVPlayer
    public init(player: AVPlayer) { self.player = player }

    public func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.allowsVideoFrameAnalysis = false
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
            Text(verbatim: url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
            if case let .audio(peaks, duration, _) = info {
                MediaAudio(url: url, peaks: peaks, duration: duration, player: $player)
            } else if info != nil {
                Text("media.unavailable", bundle: .module)
            } else { ProgressView() }
        }
        .frame(maxWidth: MediaThumbnail.Layout.card.size.width)
        .padding(24)
        .task {
            info = await Task.detached { [url] in await MediaInspection.read(url, kind: .audio, page: 0) }.value
        }
        .onDisappear { player?.pause() }
    }
}

/// The chat and file preview share one set of controls, laid over the video.
public struct MediaMovie: View {
    let url: URL
    let poster: CGImage?
    let duration: Double
    let aspectRatio: CGFloat
    let save: (() -> Void)?
    let preview: () -> Void
    @Binding var player: AVPlayer?
    @State private var playing = false
    @State private var elapsed = 0.0
    @State private var dragging = false
    @State private var speed: Float = 1
    @State private var volume: Float = 1
    @State private var showingVolume = false
    @State private var idle = false
    @State private var lastMotion = ContinuousClock.now

    init(url: URL, poster: CGImage?, duration: Double, player: Binding<AVPlayer?>,
         save: @escaping () -> Void, preview: @escaping () -> Void) {
        self.url = url
        self.poster = poster
        self.duration = duration
        self._player = player
        self.save = save
        self.preview = preview
        self.aspectRatio = poster.map { CGFloat($0.width) / CGFloat($0.height) } ?? 16 / 9
    }

    public init(url: URL, videoSize: CGSize, duration: Double, player: Binding<AVPlayer?>,
                preview: @escaping () -> Void) {
        self.url = url
        self.poster = nil
        self.duration = duration
        self._player = player
        self.aspectRatio = videoSize.width / videoSize.height
        self.save = nil
        self.preview = preview
    }

    public var body: some View {
        Color.black.aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                if let player {
                    NativeMoviePlayer(player: player)
                        .onReceive(player.publisher(for: \.timeControlStatus).receive(on: RunLoop.main)) { _ in
                            playing = player.timeControlStatus != .paused
                            if !playing { syncTime() }
                        }
                } else if let poster {
                    Image(decorative: poster, scale: 2).resizable().scaledToFit()
                }
            }
            .overlay {
                Button(action: toggle) { Color.clear.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(playLabel)
                    .onKeyPress(.leftArrow) { seek(elapsed - 5); return .handled }
                    .onKeyPress(.rightArrow) { seek(elapsed + 5); return .handled }
            }
            .mediaHoverOverlay(pinned: dragging || showingVolume, idle: idle) {
                ZStack(alignment: .topTrailing) {
                    transport.frame(maxHeight: .infinity, alignment: .bottom)
                    MediaFileActions(save: save, preview: preview)
                }
            }
            .onContinuousHover { phase in
                if case .active = phase {
                    lastMotion = .now
                    idle = false
                }
            }
            .fixedSize(horizontal: false, vertical: save != nil)
            .task(id: playing) {
                lastMotion = .now
                idle = false
                while playing && !Task.isCancelled {
                    idle = lastMotion.duration(to: .now) > .seconds(2)
                    syncTime()
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                }
            }
    }

    private var playLabel: Text { Text(playing ? "media.pause" : "media.play", bundle: .module) }

    private var transport: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Button(action: toggle) {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .buttonStyle(MediaButtonStyle())
                    .help(playLabel).accessibilityLabel(playLabel)
                    if width >= 600 {
                        jumpButton(-10)
                        jumpButton(10)
                    }
                    if width >= 190 {
                        HStack(spacing: 4) {
                            Text(verbatim: mediaTime(elapsed))
                            if width >= 320 {
                                Text(verbatim: "/").foregroundStyle(.white.opacity(0.55))
                                Text(verbatim: mediaTime(duration)).foregroundStyle(.white.opacity(0.85))
                            }
                        }
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .lineLimit(1).fixedSize()
                    }
                    Spacer(minLength: 0)
                    if width >= 400, save == nil, let player {
                        MovieRoutePicker(player: player).frame(width: 26, height: 26)
                    }
                    PlaybackSpeedMenu(speed: $speed, player: player)
                    volumeButton
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                timeline
            }
        }
        .frame(height: 41)
        .environment(\.colorScheme, .dark)
        .background(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.48), .black.opacity(0.76)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 76)
                .mask {
                    LinearGradient(colors: [.black, .black.opacity(0.9), .black.opacity(0.18),
                                            .black.opacity(0.9), .black], startPoint: .leading, endPoint: .trailing)
                }
                .allowsHitTesting(false)
        }
    }

    private var timeline: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let x = width * elapsed / duration
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.4)).frame(height: 2.5)
                Capsule().fill(.white).frame(width: x, height: 2.5)
                Circle().fill(.white)
                    .frame(width: 8, height: 8)
                    .scaleEffect(dragging ? 1.35 : 1)
                    .offset(x: x - 4)
            }
            .shadow(color: .black.opacity(0.3), radius: 1, y: 1)
            .frame(height: proxy.size.height)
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
        .frame(height: 15)
        .padding(.horizontal, 15)
        .focusable()
        .onKeyPress(.leftArrow) { seek(elapsed - 5); return .handled }
        .onKeyPress(.rightArrow) { seek(elapsed + 5); return .handled }
        .accessibilityElement()
        .accessibilityLabel(Text("media.position", bundle: .module))
        .accessibilityValue(Text(verbatim: mediaTime(elapsed)))
        .accessibilityAdjustableAction { direction in seek(elapsed + (direction == .increment ? 5 : -5)) }
    }

    private var volumeButton: some View {
        Button { showingVolume.toggle() } label: {
            Image(systemName: volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 13))
        }
        .buttonStyle(MediaButtonStyle())
        .help(Text("media.volume", bundle: .module))
        .accessibilityLabel(Text("media.volume", bundle: .module))
        .popover(isPresented: $showingVolume) {
            Slider(value: $volume, in: 0...1)
                .accessibilityLabel(Text("media.volume", bundle: .module))
                .frame(width: 110).padding(12)
        }
        .onChange(of: volume) { player?.volume = volume }
    }

    private func jumpButton(_ offset: Int) -> some View {
        let label = Text(offset < 0 ? "media.back10" : "media.forward10", bundle: .module)
        return Button { seek(elapsed + Double(offset)) } label: {
            Image(systemName: offset < 0 ? "gobackward.10" : "goforward.10").font(.system(size: 14))
        }
        .buttonStyle(MediaButtonStyle())
        .help(label).accessibilityLabel(label)
    }

    private func prepare() -> AVPlayer {
        if let player { return player }
        let movie = AVPlayer(url: url)
        movie.volume = volume
        player = movie
        return movie
    }

    private func syncTime() {
        guard !dragging, let seconds = player?.currentTime().seconds, seconds.isFinite else { return }
        elapsed = min(duration, max(0, seconds))
    }

    private func seek(_ seconds: Double) {
        elapsed = min(duration, max(0, seconds))
        prepare().seek(to: CMTime(seconds: elapsed, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func toggle() {
        if let player, player.timeControlStatus != .paused {
            player.pause()
        } else {
            let movie = prepare()
            if elapsed >= duration - 0.05 { seek(0) }
            MediaPlayback.play(movie, at: speed)
        }
    }
}

private struct MovieRoutePicker: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVRoutePickerView { AVRoutePickerView() }
    func updateNSView(_ view: AVRoutePickerView, context: Context) { view.player = player }
}

private struct PlaybackSpeedMenu: View {
    @Binding var speed: Float
    let player: AVPlayer?

    var body: some View {
        Menu {
            Picker(selection: $speed) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { value in
                    Text(verbatim: String(format: "%g×", value)).tag(value)
                }
            } label: { Text("media.speed", bundle: .module) }
            .pickerStyle(.inline)
        } label: {
            Text(verbatim: String(format: "%g×", speed))
                .font(.system(size: 12, weight: .medium)).frame(minWidth: 32, minHeight: 26)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(Text("media.speed", bundle: .module))
        .accessibilityLabel(Text("media.speed", bundle: .module))
        .onChange(of: speed) { MediaPlayback.updateSpeed(speed, for: player) }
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
            PlaybackSpeedMenu(speed: $rate, player: player)
                .foregroundStyle(VeilTheme.secondaryText)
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
        .onDisappear {
            player?.pause()
            playing = false
        }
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
        if let player, player.timeControlStatus != .paused {
            player.pause()
            playing = false
        } else {
            let audio = player ?? AVPlayer(url: url)
            player = audio
            seek(elapsed >= duration - 0.05 ? 0 : elapsed)
            MediaPlayback.play(audio, at: rate)
            playing = true
        }
    }
}
