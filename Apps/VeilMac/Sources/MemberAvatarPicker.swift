import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

extension VPTeamMember {
    var author: MessageAuthor { MessageAuthor(name: name, glyph: avatar, color: color) }
}

enum MemberLook {
    // Declaration order keeps the existing automatic assignments stable.
    enum Swatch: String, CaseIterable {
        case sky = "#5496E5", gold = "#E9B43B", mint = "#59BBA4", lavender = "#8569ED", coral = "#DF5946"
        case apricot = "#EA923C", rose = "#D3629C", ink = "#101015", teal = "#278893", clay = "#A76A4A"
        case white = "#FFFFFF", black = "#000000", brown = "#A16C39", red = "#FB2C3F", orange = "#FE6A10"
        case amber = "#F69312", green = "#13C16F", turquoise = "#15B8A3", blue = "#1E86FC"
        case violet = "#905AFA", pink = "#F93498", grey = "#959595"
    }

    static let colors = Swatch.allCases.map(\.rawValue)
    static let palette: [Swatch] = [
        .coral, .apricot, .gold, .mint, .teal, .sky, .lavender, .rose, .clay, .ink, .white,
        .red, .orange, .amber, .green, .turquoise, .blue, .violet, .pink, .brown, .black, .grey
    ]

    static func fresh(among members: [VPTeamMember]) -> (glyph: String, color: String) {
        let used = Set(members.map { MemberAvatarStyle(token: $0.avatar).form })
        let usedColors = Set(members.map(\.color))
        let forms = MemberAvatarStyle.Form.allCases
        let form = forms.first { !used.contains($0) } ?? forms[members.count % forms.count]
        let color = colors.first { !usedColors.contains($0) } ?? colors[members.count % colors.count]
        return (MemberAvatarStyle(form: form, eyes: .natural).token, color)
    }
}

/// All controls edit the sheet's draft. The preview is the same view the chat uses.
struct MemberAvatarPicker: View {
    @Binding var glyph: String
    @Binding var color: String

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: MessageAuthor?
    @State private var sample: MessageAuthor?
    @State private var step = Step.shape
    @State private var forward = true
    @State private var finished = false
    @State private var bounce = 0
    @Namespace private var geometry

    private enum Step: Int, CaseIterable {
        case shape, material, eyes, color

        var label: LocalizedStringKey {
            switch self {
            case .shape: "team.editor.shape"
            case .material: "team.editor.material"
            case .eyes: "team.editor.eyes"
            case .color: "team.editor.color"
            }
        }
    }

    private var style: MemberAvatarStyle { MemberAvatarStyle(token: glyph) }
    private var tint: Binding<Color> {
        Binding(get: { MessageAuthor(name: "", color: color).tintColor ?? VeilTheme.chatAccent }, set: { value in
            guard let rgb = NSColor(value).usingColorSpace(.sRGB) else { return }
            let bytes = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map { Int(min(255, max(0, ($0 * 255).rounded()))) }
            color = String(format: "#%02X%02X%02X", bytes[0], bytes[1], bytes[2])
        })
    }

    private func setting<Value>(_ key: WritableKeyPath<MemberAvatarStyle, Value>) -> Binding<Value> {
        Binding(get: { style[keyPath: key] }, set: { value in
            var next = style
            next[keyPath: key] = value
            glyph = next.token
            bounce += 1
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            if finished {
                summary
            } else {
                editor
            }
        }
        .font(.system(size: 12))
        .padding(.vertical, 4)
        .onChange(of: glyph) { clearPreview() }
        .onChange(of: color) { clearPreview() }
        .onChange(of: isEnabled) { clearPreview() }
        .task(id: hovered) {
            // Do not animate through every choice that the pointer crosses.
            guard let hovered else { return }
            do { try await Task.sleep(for: .milliseconds(110)) } catch { return }
            if self.hovered == hovered { sample = hovered }
        }
    }

    private var editor: some View {
        HStack(spacing: 20) {
            VStack(spacing: 14) {
                preview
                Button(action: shuffle) {
                    Label("team.editor.shuffle", systemImage: "shuffle").frame(minHeight: 19)
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .accessibilityIdentifier("team.editor.shuffle")
            }
            .frame(width: 156)

            VStack(spacing: 14) {
                progress.frame(height: 30)
                ZStack {
                    choices
                        .id(step)
                        .transition(pageTransition)
                }
                .frame(height: 156)
                .clipped()
                navigation.frame(height: 30)
            }
        }
    }

    private var summary: some View {
        HStack(spacing: 14) {
            MemberAvatarView(MessageAuthor(name: "", glyph: glyph, color: color), size: 58)
                .matchedGeometryEffect(id: "avatar", in: geometry)
            caption(style, alignment: .leading)
            Spacer()
            Button {
                withAnimation(motion) {
                    step = .shape
                    finished = false
                }
            } label: {
                Label("team.editor.avatar_edit", systemImage: "pencil")
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .accessibilityIdentifier("team.editor.avatar_edit")
        }
        .padding(.vertical, 5)
    }

    private var motion: Animation? { reduceMotion ? nil : .smooth(duration: 0.24) }

    private var pageTransition: AnyTransition {
        if reduceMotion { return .identity }
        let offset: CGFloat = forward ? 24 : -24
        return .asymmetric(insertion: .offset(x: offset), removal: .offset(x: -offset)).combined(with: .opacity)
    }

    private func go(to destination: Step) {
        guard step != destination else { return }
        clearPreview()
        forward = destination.rawValue > step.rawValue
        withAnimation(motion) { step = destination }
        bounce += 1
    }

    private func clearPreview() {
        hovered = nil
        sample = nil
    }

    private func hover(_ candidate: MessageAuthor, inside: Bool) {
        if inside && isEnabled && !finished {
            hovered = candidate
        } else if hovered == candidate {
            clearPreview()
        }
    }

    private var preview: some View {
        let author = sample ?? MessageAuthor(name: "", glyph: glyph, color: color)
        let look = MemberAvatarStyle(token: author.glyph)
        let shade = author.tintColor ?? VeilTheme.chatAccent
        let panel = RoundedRectangle(cornerRadius: 17, style: .continuous)
        return VStack(spacing: 9) {
            character(author, look: look)
                .matchedGeometryEffect(id: "avatar", in: geometry)
            caption(look, alignment: .center)
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
        .frame(height: 200)
        .background {
            panel.fill(VeilTheme.surface)
                .overlay(panel.fill(LinearGradient(colors: [shade.opacity(0.06), shade.opacity(0.18)],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing)))
                .overlay(panel.strokeBorder(.primary.opacity(0.055)))
                .animation(motion, value: author.color)
        }
    }

    private func caption(_ look: MemberAvatarStyle, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 4) {
            Text(look.form.label).font(.system(size: 13, weight: .semibold))
            HStack(spacing: 4) {
                Text(look.material.label)
                Text(verbatim: "·")
                Text(look.eyes.label)
            }
            .font(.system(size: 11.5))
            .foregroundStyle(VeilTheme.primaryText.opacity(0.68))
        }
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .accessibilityElement(children: .combine)
    }

    private func character(_ author: MessageAuthor, look: MemberAvatarStyle) -> some View {
        let elastic = look.material == .jelly
        return ZStack {
            MemberAvatarView(author, size: 116, brushable: true)
                .id(author.glyph)
                .transition(.scale(scale: 0.9).combined(with: .opacity))
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: author.glyph)
        .keyframeAnimator(initialValue: CGFloat.zero, trigger: reduceMotion ? 0 : bounce) { content, phase in
            // Stretch as the character lifts and squash as it touches down.
            let stretch = phase * (elastic ? 0.15 : 0.075)
            content
                .scaleEffect(x: 1 - stretch * 0.8, y: 1 + stretch, anchor: .bottom)
                .offset(y: -max(0, phase) * 7)
        } keyframes: { _ in
            CubicKeyframe(-0.72, duration: 0.085)
            CubicKeyframe(0.86, duration: 0.14)
            CubicKeyframe(-0.34, duration: 0.125)
            SpringKeyframe(0, duration: 0.3, spring: .bouncy)
        }
        .contentShape(Rectangle())
        .onTapGesture { if isEnabled && !reduceMotion { bounce += 1 } }
        .help(look.material == .plush ? Text("team.editor.brush") : Text(look.form.label))
    }

    private var progress: some View {
        HStack(spacing: 6) {
            ForEach(Step.allCases, id: \.self) { item in
                if item != .shape {
                    Capsule()
                        .fill(item.rawValue <= step.rawValue ? VeilTheme.chatAccent.opacity(0.6) : VeilTheme.border)
                        .frame(height: 1)
                        .accessibilityHidden(true)
                }
                stepButton(item)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("team.editor.avatar"))
        .accessibilityIdentifier("team.editor.avatar.tabs")
    }

    private func stepButton(_ item: Step) -> some View {
        let selected = step == item
        let complete = item.rawValue < step.rawValue
        return Button { go(to: item) } label: {
            HStack(spacing: 6) {
                ZStack {
                    Circle().fill(selected ? VeilTheme.chatAccent : complete ? VeilTheme.chatSelected : VeilTheme.surface)
                    if complete {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                    } else {
                        Text(verbatim: String(item.rawValue + 1)).font(.system(size: 11, weight: .semibold))
                    }
                }
                .frame(width: 20, height: 20)
                .foregroundStyle(selected ? VeilTheme.surfaceRaised : complete ? VeilTheme.chatAccent : VeilTheme.chatInk)
                .accessibilityHidden(true)
                Text(item.label)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? VeilTheme.chatAccent : VeilTheme.chatInk)
            }
            .padding(.horizontal, 4)
            .frame(height: 28)
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .accessibilityLabel(Text(item.label))
        .accessibilityValue(Text(verbatim: "\(item.rawValue + 1) / \(Step.allCases.count)"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("team.editor.tab.\(item)")
    }

    private var hint: LocalizedStringKey {
        switch step {
        case .shape: "team.editor.hint.shape"
        case .material where style.material == .plush: "team.editor.brush"
        case .material where style.material == .jelly && !reduceMotion: "team.editor.hint.jelly"
        case .material: "team.editor.hint.material"
        case .eyes: "team.editor.hint.eyes"
        case .color: "team.editor.hint.color"
        }
    }

    private var navigation: some View {
        HStack(spacing: 10) {
            Text(hint).foregroundStyle(VeilTheme.chatInk).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let previous = Step(rawValue: step.rawValue - 1) {
                Button { go(to: previous) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left").imageScale(.small)
                        Text("onboarding.back")
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .fixedSize()
                .accessibilityIdentifier("team.editor.avatar.back")
            }
            if let next = Step(rawValue: step.rawValue + 1) {
                Button { go(to: next) } label: {
                    HStack(spacing: 6) {
                        Text("team.editor.avatar_next")
                        Image(systemName: "arrow.right").imageScale(.small)
                    }
                    .frame(minWidth: 54, minHeight: 19)
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .accessibilityHint(Text(next.label))
                .accessibilityIdentifier("team.editor.avatar.next")
            } else {
                Button {
                    clearPreview()
                    withAnimation(motion) { finished = true }
                } label: {
                    Label("action.done", systemImage: "checkmark").frame(minWidth: 54, minHeight: 19)
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .accessibilityIdentifier("team.editor.avatar.finish")
            }
        }
    }

    @ViewBuilder private var choices: some View {
        switch step {
        case .shape:
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 9), spacing: 4) {
                ForEach(MemberAvatarStyle.Form.allCases, id: \.self) { form in
                    choice(\.form, form, label: form.label, size: 28)
                        .accessibilityIdentifier("team.editor.avatar.\(form.rawValue)")
                }
            }
        case .material:
            HStack(spacing: 8) {
                ForEach(MemberAvatarStyle.Material.allCases, id: \.self) { material in
                    choice(\.material, material, label: material.label, size: 58, showName: true)
                        .accessibilityIdentifier("team.editor.material.\(material.rawValue)")
                }
            }
        case .eyes:
            VStack(spacing: 8) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 7), spacing: 3) {
                    ForEach(MemberAvatarStyle.Eyes.allCases, id: \.self) { eyes in
                        choice(\.eyes, eyes, label: eyes.label, size: 31)
                            .accessibilityIdentifier("team.editor.eyes.\(eyes.rawValue)")
                    }
                }
                HStack(spacing: 12) {
                    Toggle("team.editor.animate", isOn: setting(\.animated))
                        .toggleStyle(.switch)
                        .tint(VeilTheme.chatAccent)
                        .accessibilityIdentifier("team.editor.animate")
                    Spacer(minLength: 0)
                    Picker("team.editor.gaze", selection: setting(\.gaze)) {
                        ForEach(MemberAvatarStyle.Gaze.allCases, id: \.self) { gaze in
                            Text(gaze.label).tag(gaze)
                        }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .accessibilityIdentifier("team.editor.gaze")
                }
                .controlSize(.small)
                .padding(.horizontal, 5)
            }
        case .color:
            palette
        }
    }

    private var palette: some View {
        VStack(spacing: 14) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 11), spacing: 6) {
                ForEach(MemberLook.palette, id: \.self) { candidate in
                    swatch(candidate.rawValue)
                }
            }
            HStack {
                ColorPicker("team.editor.custom_color", selection: tint, supportsOpacity: false)
                    .fixedSize()
                Spacer()
                Text(verbatim: color.uppercased()).monospaced().foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func swatch(_ candidate: String) -> some View {
        let author = MessageAuthor(name: "", glyph: glyph, color: candidate)
        let selected = color.uppercased() == candidate
        return Button {
            color = candidate
            bounce += 1
        } label: {
            Circle()
                .fill(author.tintColor ?? VeilTheme.chatAccent)
                .overlay(Circle().strokeBorder(.primary.opacity(0.12)))
                .frame(width: 26, height: 26)
                .scaleEffect(hovered == author && !selected && !reduceMotion ? 1.10 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered == author)
                .frame(width: 34, height: 34)
                .overlay {
                    if selected { Circle().strokeBorder(VeilTheme.primaryText, lineWidth: 1.5) }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hover(author, inside: $0) }
        .help(Text(verbatim: candidate))
        .accessibilityLabel(Text("team.editor.color"))
        .accessibilityValue(Text(verbatim: candidate))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func choice<Value: Equatable>(_ key: WritableKeyPath<MemberAvatarStyle, Value>, _ value: Value,
                                          label: LocalizedStringKey, size: CGFloat, showName: Bool = false) -> some View {
        var candidate = style
        let selected = candidate[keyPath: key] == value
        candidate[keyPath: key] = value
        let author = MessageAuthor(name: "", glyph: candidate.token, color: color)
        let border = RoundedRectangle(cornerRadius: showName ? 14 : 9, style: .continuous)
        return Button {
            glyph = author.glyph
            bounce += 1
        } label: {
            VStack(spacing: 11) {
                MemberAvatarView(author, size: size, animate: false)
                    .scaleEffect(hovered == author && !selected && !reduceMotion ? 1.08 : 1)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered == author)
                if showName {
                    Text(label).fontWeight(selected ? .semibold : .medium)
                        .foregroundStyle(selected ? VeilTheme.chatAccent : VeilTheme.chatInk)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: showName ? 124 : size + 8)
            .background {
                if selected {
                    border.fill(VeilTheme.chatSelected)
                        .overlay(border.strokeBorder(VeilTheme.chatAccent, lineWidth: 1.5))
                } else if showName {
                    border.fill(hovered == author ? VeilTheme.rowHover : VeilTheme.surface)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: showName ? 14 : 9))
        .onHover { hover(author, inside: $0) }
        .accessibilityLabel(Text(label))
        .help(Text(label))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func shuffle() {
        clearPreview()
        bounce += 1
        var next = style
        next.form = MemberAvatarStyle.Form.allCases.filter { $0 != style.form }.randomElement() ?? .cat
        next.eyes = MemberAvatarStyle.Eyes.allCases.randomElement() ?? .natural
        next.material = MemberAvatarStyle.Material.allCases.randomElement() ?? .flat
        glyph = next.token
        color = MemberLook.colors.filter { $0 != color.uppercased() }.randomElement() ?? MemberLook.colors[0]
    }
}

private extension MemberAvatarStyle.Material {
    var label: LocalizedStringKey {
        switch self {
        case .flat: "team.avatar.flat"
        case .plush: "team.avatar.plush"
        case .jelly: "team.avatar.jelly"
        case .sticker: "team.avatar.sticker"
        case .matrix: "team.avatar.matrix"
        }
    }
}

private extension MemberAvatarStyle.Gaze {
    var label: LocalizedStringKey {
        switch self {
        case .auto: "team.avatar.gaze.auto"
        case .center: "team.avatar.gaze.center"
        case .up: "team.avatar.gaze.up"
        case .side: "team.avatar.gaze.side"
        }
    }
}

private extension MemberAvatarStyle.Form {
    var label: LocalizedStringKey {
        switch self {
        case .circle: "team.avatar.circle"
        case .triangle: "team.avatar.triangle"
        case .diamond: "team.avatar.diamond"
        case .squircle: "team.avatar.squircle"
        case .capsule: "team.avatar.capsule"
        case .hexagon: "team.avatar.hexagon"
        case .pebble: "team.avatar.pebble"
        case .puff: "team.avatar.puff"
        case .droplet: "team.avatar.droplet"
        case .spirit: "team.avatar.spirit"
        case .spark: "team.avatar.spark"
        case .pentagon: "team.avatar.pentagon"
        case .octopus: "team.avatar.octopus"
        case .blossom: "team.avatar.blossom"
        case .bean: "team.avatar.bean"
        case .cat: "team.avatar.cat"
        case .cloud: "team.avatar.cloud"
        case .drop: "team.avatar.drop"
        case .bunny: "team.avatar.bunny"
        case .blob: "team.avatar.blob"
        case .tile: "team.avatar.tile"
        case .peak: "team.avatar.peak"
        case .star: "team.avatar.star"
        case .ghost: "team.avatar.ghost"
        case .bear: "team.avatar.bear"
        case .sprout: "team.avatar.sprout"
        case .heart: "team.avatar.heart"
        case .flame: "team.avatar.flame"
        case .fish: "team.avatar.fish"
        case .flower: "team.avatar.flower"
        case .mushroom: "team.avatar.mushroom"
        case .planet: "team.avatar.planet"
        case .bat: "team.avatar.bat"
        case .crown: "team.avatar.crown"
        }
    }
}

private extension MemberAvatarStyle.Eyes {
    var label: LocalizedStringKey {
        switch self {
        case .natural: "team.avatar.natural"
        case .intent: "team.avatar.intent"
        case .curious: "team.avatar.curious"
        case .unsure: "team.avatar.unsure"
        case .smile: "team.avatar.smile"
        case .surprise: "team.avatar.surprise"
        case .concern: "team.avatar.concern"
        case .firm: "team.avatar.firm"
        case .drowsy: "team.avatar.drowsy"
        case .glance: "team.avatar.glance"
        case .round: "team.avatar.round"
        case .grin: "team.avatar.grin"
        case .focus: "team.avatar.focus"
        case .wink: "team.avatar.wink"
        case .sleepy: "team.avatar.sleepy"
        case .calm: "team.avatar.calm"
        case .squeeze: "team.avatar.squeeze"
        case .sparkle: "team.avatar.sparkle"
        case .love: "team.avatar.love"
        }
    }
}
