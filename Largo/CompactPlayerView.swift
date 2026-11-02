#if os(iOS)
import SwiftUI
import MediaPlayer
import LargoCore

/// iPhone layout in the style of the Podcasts "Now Playing" screen:
/// waveform square on top, title, song overview with times, then one row of controls.
struct CompactPlayerView: View {
    @ObservedObject var player: AudioPlayer

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                if player.hasStems {
                    StemsButton(player: player, arrowEdge: .top)
                        .padding(.trailing, 4)
                }
                Button { player.isImporterPresented = true } label: {
                    Label("Open…", systemImage: "folder").labelStyle(.iconOnly)
                }
            }
            .padding(.bottom, 6)

            // The "cover": scrolling waveform with the chord lane.
            ScrollingTimelineView(player: player)
                .aspectRatio(1, contentMode: .fit)

            Spacer(minLength: 16)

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

            Spacer(minLength: 16)

            PositionSlider(player: player)

            Spacer(minLength: 16)

            controlsRow

            Spacer(minLength: 16)

            volumeRow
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
            Button { player.skip(by: -5) } label: {
                Image(systemName: "gobackward.5").font(.system(size: 30))
            }
            .accessibilityLabel("Back 5 seconds")
            Spacer()
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 46))
                    .frame(width: 56, height: 56)
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Spacer()
            Button { player.skip(by: 5) } label: {
                Image(systemName: "goforward.5").font(.system(size: 30))
            }
            .accessibilityLabel("Forward 5 seconds")
            Spacer()
            KeyButton(player: player).frame(width: 56)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.transport)
    }
}

/// Position in the song, like the progress slider in Music and Podcasts: thin, thicker while dragged,
/// and it moves by how far you drag. The song jumps when you let go (while dragging only the times
/// follow), so playback doesn't stutter. The loop is marked on the track.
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
