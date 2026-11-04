#if os(iOS)
import SwiftUI
import MediaPlayer
import LargoCore

/// iPhone layout in the style of the Podcasts "Now Playing" screen:
/// waveform square on top, title, song overview with times, then one row of controls.
/// In landscape, like Apple Music: the waveform on the left, everything else on the right.
struct CompactPlayerView: View {
    @ObservedObject var player: AudioPlayer
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        if verticalSizeClass == .compact {
            landscape
        } else {
            portrait
        }
    }

    private var portrait: some View {
        VStack(spacing: 0) {
            topButtons
                .padding(.bottom, 6)

            // The "cover": scrolling waveform with the chord lane.
            ScrollingTimelineView(player: player)
                .aspectRatio(1, contentMode: .fit)

            Spacer(minLength: 16)
            titleRow
            Spacer(minLength: 16)
            PositionSlider(player: player)
            Spacer(minLength: 16)
            controlsRow
            Spacer(minLength: 16)
            volumeRow
        }
    }

    private var landscape: some View {
        HStack(spacing: 28) {
            ScrollingTimelineView(player: player)
                .aspectRatio(1, contentMode: .fit)
            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    titleRow
                    topButtons
                }
                Spacer(minLength: 8)
                PositionSlider(player: player)
                Spacer(minLength: 8)
                controlsRow
                Spacer(minLength: 8)
                volumeRow
            }
            .frame(maxWidth: 460)
        }
    }

    /// Mixer and Open, at the top right.
    private var topButtons: some View {
        HStack {
            Spacer()
            if player.hasStems {
                StemsButton(player: player, arrowEdge: .top)
                    .padding(.trailing, 4)
            }
            Button { player.isImporterPresented = true } label: {
                Label("Open…", systemImage: "folder").labelStyle(.iconOnly)
            }
            .foregroundStyle(.primary) // white on the cover-art background, like the other controls
        }
        .fixedSize(horizontal: verticalSizeClass == .compact, vertical: false)
    }

    private var titleRow: some View {
        HStack(spacing: 12) {
            CoverArt(image: player.artwork, size: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text(player.songTitle)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Text(player.keyAndTempo.isEmpty ? " " : player.keyAndTempo)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// System volume, like the slider at the bottom of the Podcasts player.
    private var volumeRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill")
            SystemVolumeSlider()
                .frame(height: 34)
            Image(systemName: "speaker.wave.3.fill")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .contain)
    }

    // MARK: Controls

    private var controlsRow: some View {
        HStack {
            SpeedButton(player: player).frame(width: 56)
            Spacer()
            ScanButton(player: player, forward: false)
            Spacer()
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 46))
                    .frame(width: 56, height: 56)
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Spacer()
            ScanButton(player: player, forward: true)
            Spacer()
            KeyButton(player: player).frame(width: 56)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.transport)
    }
}

/// ⏪ and ⏩ like in Apple Music: tap to jump to the beginning or the end, press and hold to
/// rewind or fast forward.
struct ScanButton: View {
    @ObservedObject var player: AudioPlayer
    let forward: Bool
    @State private var isPressed = false
    @State private var isScanning = false
    @State private var holdTask: Task<Void, Never>?

    var body: some View {
        Image(systemName: forward ? "forward.fill" : "backward.fill")
            .font(.system(size: 30))
            .frame(width: 56, height: 56)
            .contentShape(Rectangle())
            .scaleEffect(isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: isPressed)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        isPressed = true
                        // Held long enough: start scanning; let go before that: it's a tap.
                        holdTask = Task {
                            try? await Task.sleep(for: .milliseconds(350))
                            guard !Task.isCancelled else { return }
                            isScanning = true
                            player.beginScan(forward: forward)
                        }
                    }
                    .onEnded { _ in
                        holdTask?.cancel()
                        holdTask = nil
                        isPressed = false
                        if isScanning {
                            isScanning = false
                            player.endScan()
                        } else if forward {
                            player.skipToEnd()
                        } else {
                            player.returnToStart()
                        }
                    }
            )
            .sensoryFeedback(.impact(weight: .light), trigger: isScanning) { _, new in new }
            .accessibilityElement()
            .accessibilityLabel(forward ? "Skip to End" : "Back to Start")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { forward ? player.skipToEnd() : player.returnToStart() }
            .accessibilityAction(named: forward ? "Forward 5 seconds" : "Back 5 seconds") {
                player.skip(by: forward ? 5 : -5)
            }
    }
}

/// The player's background, like in Apple Music: the cover art filling the screen, strongly
/// blurred and a little darkened, so the song's colors fill the screen.
struct ArtworkBackground: View {
    let image: Image?

    var body: some View {
        GeometryReader { geo in
            (image ?? Image(.defaultCover))
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: geo.size.width, height: geo.size.height)
                .blur(radius: 70, opaque: true)
                .saturation(0.9)
                .overlay(Color.black.opacity(0.4))
                .clipped()
        }
        .ignoresSafeArea()
    }
}

/// Position in the song, like the progress slider in Music and Podcasts: thin, thicker while dragged,
/// and it moves by how far you drag. The song jumps when you let go (while dragging only the times
/// follow), so playback doesn't stutter. The loops are marked on the track (the active one stronger).
struct PositionSlider: View {
    @ObservedObject var player: AudioPlayer
    @State private var dragStartTime: Double?
    @State private var dragTime: Double?
    private var isDragging: Bool { dragTime != nil }

    var body: some View {
        let time = dragTime ?? player.currentTime
        let duration = max(player.duration, 0.001)
        VStack(spacing: 2) {
            GeometryReader { geo in
                let width = geo.size.width
                let height: CGFloat = isDragging ? 12 : 7
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.primary.opacity(isDragging ? 0.2 : 0.14))
                    Rectangle()
                        .fill(Color.primary.opacity(isDragging ? 0.85 : 0.6))
                        .frame(width: CGFloat(time / duration) * width)
                    ForEach(player.otherLoops) { loop in
                        Rectangle()
                            .fill(Color.brand.opacity(0.2))
                            .frame(width: max(2, CGFloat((loop.end - loop.start) / duration) * width))
                            .offset(x: CGFloat(loop.start / duration) * width)
                    }
                    if let a = player.loopStart, let b = player.loopEnd {
                        Rectangle()
                            .fill(Color.brand.opacity(player.loopEnabled ? 0.6 : 0.3))
                            .frame(width: max(2, CGFloat((b - a) / duration) * width))
                            .offset(x: CGFloat(a / duration) * width)
                    }
                }
                .frame(height: height)
                .clipShape(Capsule())
                .frame(maxHeight: .infinity) // vertically centered in a taller touch area
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            if dragStartTime == nil { dragStartTime = player.currentTime }
                            let t = dragStartTime! + Double(g.translation.width / max(width, 1)) * duration
                            dragTime = min(max(t, 0), player.duration)
                        }
                        .onEnded { _ in
                            // A tap without dragging leaves the position alone.
                            if let t = dragTime, t != dragStartTime { player.seek(to: t) }
                            dragStartTime = nil
                            dragTime = nil
                        }
                )
            }
            .frame(height: 28)
            HStack {
                Text(clock(time))
                Spacer()
                Text("-" + clock(max(0, player.duration - time)))
            }
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(isDragging ? .primary : .secondary)
        }
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isDragging)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Position")
        .accessibilityValue(clock(player.currentTime))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: player.skip(by: 5)
            case .decrement: player.skip(by: -5)
            @unknown default: break
            }
        }
    }
}

/// The system volume slider (same volume as the side buttons and Control Center).
/// Apps can't set the system volume any other way; it also offers the AirPlay route button.
struct SystemVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = CenteredVolumeView(frame: .zero)
        view.tintColor = .label // filled part in the same color as the controls
        return view
    }

    func updateUIView(_ view: MPVolumeView, context: Context) {}
}

/// MPVolumeView doesn't center its slider vertically in the space it's given, so the track sat
/// off-center next to the speaker icons. This puts the slider in the vertical middle.
private final class CenteredVolumeView: MPVolumeView {
    override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect {
        var rect = super.volumeSliderRect(forBounds: bounds)
        rect.origin.y = bounds.midY - rect.height / 2
        return rect
    }
}

#if DEBUG
#Preview("iPhone player") {
    CompactPlayerView(player: PreviewData.player())
        .padding(14)
}

#Preview("Pitch popover") {
    PitchPopover(player: PreviewData.player(semitones: 2))
}

#Preview("Speed popover") {
    SpeedPopover(player: PreviewData.player(rate: 0.7))
}
#endif // DEBUG
#endif
