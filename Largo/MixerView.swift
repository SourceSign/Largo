import SwiftUI

/// Opens the mixer once the song has been separated into instruments; while it's being separated,
/// a ring fills up instead (like a download in the App Store).
struct StemsButton: View {
    @ObservedObject var player: AudioPlayer
    /// .top when the button sits at the top of the screen, so a popover opens downwards.
    var arrowEdge: Edge = .bottom
    @State private var isPresented = false

    var body: some View {
        Button { isPresented = true } label: {
            Group {
                if let progress = player.stemProgress {
                    ZStack {
                        Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 2.5)
                        Circle().trim(from: 0, to: progress)
                            .stroke(Color.brand, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(.linear(duration: 0.3), value: progress)
                    }
                    .frame(width: 20, height: 20)
                    .accessibilityLabel("Separating instruments")
                    .accessibilityValue("\(Int(progress * 100)) percent")
                } else {
                    Image(systemName: "slider.vertical.3")
                        .font(.title3)
                        .foregroundStyle(player.isMixed ? Color.brand : Color.transport)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityLabel("Mixer")
        .help("Mixer")
        .popover(isPresented: $isPresented, arrowEdge: arrowEdge) {
            MixerView(player: player)
                // iPhone: a sheet from the bottom, with room for all channels.
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.height(player.mixScopes.count > 1 ? 490 : 440)])
                .presentationDragIndicator(.visible)
        }
    }
}

/// A mixing desk in gray: one channel strip per instrument, with a fader, mute and solo.
struct MixerView: View {
    @ObservedObject var player: AudioPlayer
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("Mixer")
                    .font(.title3.weight(.bold))
                Spacer()
                Button(player.mixScope == .song ? "Reset" : "Use Song Mix") {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { player.resetMixer() }
                }
                .foregroundStyle(Color.brand)
                .opacity(player.canResetMixer ? 1 : 0)
                .disabled(!player.canResetMixer)
            }
            if !player.stems.isEmpty && player.mixScopes.count > 1 { scopePicker }
            if let progress = player.stemProgress {
                separating(progress)
            } else {
                HStack(alignment: .top, spacing: 6) {
                    ForEach(Instrument.ordered(player.stems)) { instrument in
                        ChannelStrip(player: player, instrument: instrument)
                    }
                }
            }
            HStack {
                Spacer()
                // The separation model's license (MIT) has to be shown in the app.
                AcknowledgementsButton()
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(20)
        .frame(width: sizeClass == .compact ? nil : 420)
        .onAppear { player.showCurrentMix() }
        #if os(macOS)
        // Like in the speed and key popovers: no focus ring around the first button when it opens.
        .focusEffectDisabled()
        #endif
    }

    /// The whole song or one of its loops: each loop can have its own mix.
    private var scopePicker: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(player.mixScopes, id: \.scope) { item in
                        let selected = item.scope == player.mixScope
                        Button { player.selectMix(item.scope) } label: {
                            HStack(spacing: 5) {
                                Text(item.title).lineLimit(1)
                                if item.hasOwnMix { Image(systemName: "slider.vertical.3").imageScale(.small) }
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(Capsule().fill(selected ? Color.brand : Color.primary.opacity(0.08)))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(item.hasOwnMix ? "Own mix" : "")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .onAppear { proxy.scrollTo(player.mixScope) }
            .onChange(of: player.mixScope) { _, scope in withAnimation { proxy.scrollTo(scope) } }
        }
    }

    private func separating(_ progress: Double) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Separating the song into instruments… \(Int(progress * 100)) %")
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            ProgressView(value: progress)
                .tint(Color.brand)
            Text("Each song is separated once. Until then it plays as it is.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 260, alignment: .top)
    }
}

/// How an instrument looks in the mixer.
struct Instrument: Identifiable {
    let id: String // the stem name, e.g. "piano"
    let name: String
    let symbol: String
    /// An image from the asset catalog (SF Symbols has no bass clef or drum), not a system symbol.
    var isCustomSymbol = false

    var image: Image { isCustomSymbol ? Image(symbol) : Image(systemName: symbol) }

    /// The parts musicians play first, "Other" last.
    static func ordered(_ stems: [String]) -> [Instrument] {
        let order = ["vocals", "guitar", "piano", "bass", "drums", "other"]
        return stems
            .sorted { (order.firstIndex(of: $0) ?? order.count) < (order.firstIndex(of: $1) ?? order.count) }
            .map { Instrument(stem: $0) }
    }

    init(stem: String) {
        id = stem
        switch stem {
        case "vocals": (name, symbol) = ("Vocals", "music.mic")
        case "guitar": (name, symbol) = ("Guitar", "guitars.fill")
        case "piano": (name, symbol) = ("Keys", "pianokeys")
        case "bass": (name, symbol, isCustomSymbol) = ("Bass", "bass.clef", true)
        case "drums": (name, symbol, isCustomSymbol) = ("Drums", "snare.drum", true)
        default: (name, symbol) = (stem.capitalized, "sparkles")
        }
    }
}

/// One channel: instrument icon (solo), level, a tall fader, mute button.
private struct ChannelStrip: View {
    @ObservedObject var player: AudioPlayer
    let instrument: Instrument
    @State private var dragStartPosition: Double?

    private static let faderHeight: CGFloat = 220

    /// The instrument's gain, 0...1 (as stored by the player).
    private var level: Double { Double(player.volume(of: instrument.id)) }
    /// Where the fader sits, 0 (bottom, off) ... 1 (top, 0 dB).
    private var position: Double { FaderLaw.position(forGain: level) }
    private var audible: Bool { player.isAudible(instrument.id) }

    var body: some View {
        VStack(spacing: 10) {
            soloButton
            Text(FaderLaw.label(forGain: level))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            fader
            muteButton
        }
        .frame(maxWidth: .infinity)
        .opacity(audible ? 1 : 0.5)
        .animation(.easeOut(duration: 0.2), value: audible)
    }

    /// The instrument's icon; tap it to hear only this instrument (solo).
    private var soloButton: some View {
        let soloed = player.soloedStems.contains(instrument.id)
        return Button { player.toggleSolo(instrument.id) } label: {
            instrument.image
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(soloed ? AnyShapeStyle(.background) : AnyShapeStyle(.primary))
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.primary.opacity(soloed ? 0.85 : 0.08)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Solo \(instrument.name)")
        .accessibilityAddTraits(soloed ? .isSelected : [])
    }

    /// Shows the level and mutes the instrument; at −∞ it brings it back instead (muting wouldn't change anything).
    private var muteButton: some View {
        let muted = player.isMuted(instrument.id)
        let silent = muted || level == 0
        return Button {
            if !muted && level == 0 {
                player.setVolume(1, of: instrument.id)
            } else {
                player.toggleMute(instrument.id)
            }
        } label: {
            // The waves light up with the fader position, like the iPhone's volume icon.
            Image(systemName: silent ? "speaker.slash.fill" : "speaker.wave.3.fill", variableValue: position)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 24, alignment: .leading) // the icon doesn't jump when waves disappear
                .foregroundStyle(silent ? .secondary : .primary)
                .frame(width: 40, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(silent ? "Unmute \(instrument.name)" : "Mute \(instrument.name)")
    }

    /// A fader like on a mixing desk: a dB scale with lines across the channel and a thin slot with
    /// the fader cap. Drag up or down anywhere on it; it moves by how far you drag.
    private var fader: some View {
        let height = Self.faderHeight
        let cap: CGFloat = 12
        // The slot runs between the cap's centre at the bottom and at the top, so marks line up with it.
        let travel = height - cap
        let y = { (p: Double) in height - cap / 2 - CGFloat(p) * travel }
        return ZStack(alignment: .topLeading) {
            Canvas { ctx, size in
                for mark in FaderLaw.marks {
                    let lineY = y(mark.position)
                    ctx.fill(Path(CGRect(x: 14, y: lineY - 0.5, width: size.width - 14, height: 1)),
                             with: .color(.primary.opacity(0.18)))
                    ctx.draw(Text(mark.text).font(.system(size: 9, weight: .medium)).monospacedDigit()
                                .foregroundStyle(.secondary),
                             at: CGPoint(x: 6, y: lineY), anchor: .center)
                }
            }
            // The slot
            Capsule()
                .fill(Color.primary.opacity(0.75))
                .frame(width: 5, height: travel)
                .offset(x: 26 - 2.5, y: cap / 2)
            // The fader cap, wider than the slot, like on a mixing desk.
            RoundedRectangle(cornerRadius: 3)
                .fill(.white)
                .frame(width: 30, height: cap)
                .overlay(Rectangle().fill(Color.black.opacity(0.6)).frame(height: 1.5))
                .shadow(color: .black.opacity(0.35), radius: 2.5, y: 1.5)
                .offset(x: 26 - 15, y: y(position) - cap / 2)
        }
        .frame(width: 48, height: height)
        .contentShape(Rectangle().inset(by: -12))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if dragStartPosition == nil { dragStartPosition = position }
                    let new = dragStartPosition! - Double(g.translation.height / travel)
                    let snapped = (min(max(new, 0), 1) * 40).rounded() / 40
                    player.setVolume(Float(FaderLaw.gain(forPosition: snapped)), of: instrument.id)
                }
                .onEnded { _ in dragStartPosition = nil }
        )
        // A click at each mark of the scale.
        .sensoryFeedback(.selection, trigger: Int((position * 5).rounded(.down)))
        .accessibilityElement()
        .accessibilityLabel("\(instrument.name) level")
        .accessibilityValue(FaderLaw.label(forGain: level) + " dB")
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.05 : -0.05
            let new = min(max(position + step, 0), 1)
            player.setVolume(Float(FaderLaw.gain(forPosition: new)), of: instrument.id)
        }
    }
}

/// How a fader position maps to loudness, like on a mixing desk: the marks are evenly spaced, so the
/// range around 0 dB gets more room than the quiet end. Below -30 dB it fades out to silence.
enum FaderLaw {
    /// dB marks and their positions (0 = bottom, 1 = top).
    static let marks: [(db: Double, position: Double, text: String)] = [
        (0, 1, "0"), (-5, 0.8, "5"), (-10, 0.6, "10"), (-20, 0.4, "20"), (-30, 0.2, "30"),
    ]
    private static let quietest = marks.last!

    static func gain(forPosition p: Double) -> Double {
        guard p > 0 else { return 0 }
        if p < quietest.position { return p / quietest.position * pow(10, quietest.db / 20) }
        for (upper, lower) in zip(marks, marks.dropFirst()) where p >= lower.position {
            let db = lower.db + (p - lower.position) / (upper.position - lower.position) * (upper.db - lower.db)
            return pow(10, db / 20)
        }
        return 1
    }

    static func position(forGain gain: Double) -> Double {
        guard gain > 0 else { return 0 }
        let db = 20 * log10(gain)
        if db <= quietest.db { return gain / pow(10, quietest.db / 20) * quietest.position }
        for (upper, lower) in zip(marks, marks.dropFirst()) where db >= lower.db {
            return lower.position + (db - lower.db) / (upper.db - lower.db) * (upper.position - lower.position)
        }
        return 1
    }

    /// "0", "−6", "−∞".
    static func label(forGain gain: Double) -> String {
        guard gain > 0.0001 else { return "−∞" }
        let db = Int((20 * log10(gain)).rounded())
        return db == 0 ? "0" : "−\(-db)"
    }
}
