import Combine

/// The few player values the menu bar shows. The app observes this instead of the player:
/// the player changes many times a second while playing, and every change rebuilt the menus,
/// which closed an open submenu (Open Recent) right away.
@MainActor
final class MenuState: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var loopEnabled = false
    @Published private(set) var hasValidLoop = false
    @Published private(set) var hasSong = false
    @Published private(set) var recentSongs: [AudioPlayer.RecentSong] = []

    init(player: AudioPlayer) {
        player.$isPlaying.removeDuplicates().assign(to: &$isPlaying)
        player.$loopEnabled.removeDuplicates().assign(to: &$loopEnabled)
        player.$loopStart.combineLatest(player.$loopEnd).map { a, b in
            guard let a, let b else { return false }
            return b - a > 0.05 // as AudioPlayer.hasValidLoop
        }
        .removeDuplicates()
        .assign(to: &$hasValidLoop)
        player.$fileURL.map { $0 != nil }.removeDuplicates().assign(to: &$hasSong)
        player.$recentSongs.assign(to: &$recentSongs) // changes only when a song is opened
    }
}
