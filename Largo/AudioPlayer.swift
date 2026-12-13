import AVFoundation
import Combine
import SwiftUI
import LargoCore
#if os(iOS)
import UIKit
#endif

/// Plays an audio file with independent speed and pitch control and an optional A–B loop.
///
/// Signal chain: AVAudioPlayerNode -> AVAudioUnitTimePitch -> main mixer.
/// The player node's sample clock counts *source* frames consumed, so the
/// playhead position stays correct at any playback rate.
@MainActor
final class AudioPlayer: ObservableObject {
    /// A song in the "Open Recent" menu.
    struct RecentSong: Identifiable {
        let id: String
        let title: String
        let artist: String?
    }

    // MARK: Published state
    @Published private(set) var fileURL: URL?
    @Published private(set) var duration: Double = 0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var isPlaying = false {
        didSet {
            #if os(iOS)
            // Keep the screen on while practicing.
            UIApplication.shared.isIdleTimerDisabled = isPlaying
            #endif
        }
    }
    /// Shows the file picker; set from the Open button and the File menu.
    @Published var isImporterPresented = false
    /// Shows the playalong export; set from its button and the File menu.
    @Published var isExportPresented = false
    /// Peak amplitudes at `waveformPeaksPerSecond` resolution, fine enough for the zoomed view.
    @Published private(set) var waveform: [Float] = []
    nonisolated static let waveformPeaksPerSecond = 200.0
    /// Seconds visible in the scrolling waveform (zoom level).
    @Published var visibleSeconds: Double = 12
    static let zoomRange = 3.0...120.0

    func zoom(by factor: Double) {
        visibleSeconds = min(max(visibleSeconds / factor, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
    }
    @Published var errorMessage: String?
    @Published private(set) var chordAnalysis: ChordAnalysis?
    /// 0...1 while chord/beat analysis runs, nil otherwise.
    @Published private(set) var analysisProgress: Double?
    @Published private(set) var beatGrid: BeatGrid?
    /// Cover art embedded in the file (MP3/M4A tags), if any.
    @Published private(set) var artwork: Image?

    /// Playback rate, 0.25 ... 2.0. Pitch is preserved.
    @Published var rate: Float = 1.0 { didSet { timePitch.rate = rate } }
    /// Transpose in semitones, -12 ... +12.
    @Published var semitones: Int = 0 { didSet { applyPitch() } }
    /// Fine tuning in cents, -50 ... +50.
    @Published var cents: Int = 0 { didSet { applyPitch() } }
    /// Largo's own volume, 0...1 (used on the Mac; iOS uses the system volume slider).
    @Published var volume: Float = 1 { didSet { engine.mainMixerNode.outputVolume = volume } }

    /// Instruments the song is separated into (empty while it plays as one track).
    @Published private(set) var stems: [String] = []
    /// The mix of the song, except in loops that have their own.
    @Published private(set) var songMix = StemMix() { didSet { applyMix() } }
    /// The active loop's own mix (nil: the song's). The other loops' are in `otherLoops`.
    @Published private(set) var loopMix: StemMix? { didSet { applyMix() } }
    /// The instrument played on its own (at most one; all others are silent). Not saved.
    @Published private(set) var soloedStems: Set<String> = [] { didSet { applyMix() } }
    /// What the mixer is showing and changing.
    enum MixScope: Hashable { case song, activeLoop, loop(LoopRegion.ID) }
    @Published private(set) var mixScope = MixScope.song
    /// The instruments button shows up once there are stems, or while they're being separated.
    var hasStems: Bool { !stems.isEmpty || stemProgress != nil }

    @Published var loopStart: Double? { didSet { applyMix() } }
    @Published var loopEnd: Double? { didSet { applyMix() } }
    @Published var loopEnabled = false { didSet { if oldValue != loopEnabled { reschedule() } } }
    /// More loops besides the active one above. Only the active one plays; tapping another
    /// makes it the active one.
    @Published private(set) var otherLoops: [LoopRegion] = [] { didSet { applyMix() } }
    /// The active loop's name, if the user gave it one.
    @Published private(set) var loopName: String?
    /// Recently opened songs for the "Open Recent" menu, newest first.
    @Published private(set) var recentSongs: [RecentSong] = []

    var hasValidLoop: Bool {
        guard let a = loopStart, let b = loopEnd else { return false }
        return b - a > 0.05
    }

    // MARK: Audio graph
    private let engine = AVAudioEngine()
    /// One player per track: the song itself, or one per stem. They all start on the same sample.
    private var players: [AVAudioPlayerNode] = []
    private var files: [AVAudioFile] = []
    /// One per stem, between its player and the mixer: the levels (none while the song is one track).
    private var gains: [(node: AVAudioUnitEffect, unit: GainUnit)] = []
    /// Mixes the tracks before time-pitch, so speed and key apply to all of them together.
    private let trackMixer = AVAudioMixerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private var sampleRate: Double = 44_100
    /// The first track, which the length and position are measured on.
    private var file: AVAudioFile? { files.first }

    /// Frame where the current schedule started, plus how the schedule is laid out.
    private var scheduleStartFrame: AVAudioFramePosition = 0
    /// Sample on the first player's clock at which the schedule starts (0: right when it was started).
    private var scheduleStartSample: AVAudioFramePosition = 0
    private var scheduledLoop: (start: AVAudioFramePosition, end: AVAudioFramePosition)?
    /// Bumped on every reschedule so completion handlers from old schedules are ignored.
    private var generation = 0
    private var timer: Timer?
    /// File we hold security-scoped access to (files from the picker or the Files app).
    private var accessedURL: URL?
    private var resumeAfterInterruption = false
    /// iOS: whether the audio session is active. Activating it can take a moment, so it happens
    /// only when needed, not on every play (iOS warns about that on the main thread).
    private var isSessionActive = false
    private var isActivatingSession = false

    // Song library (see SongLibrary): the current song's id and settings, saved automatically.
    private var songID: String?
    private var songSettings: SongSettings?
    /// Bar settings to re-apply once beat detection has finished.
    private var pendingBars: (beatsPerBar: Int?, downbeatOffset: Int?)?
    private var autosave: AnyCancellable?

    init() {
        engine.attach(trackMixer)
        engine.attach(timePitch)
        engine.connect(trackMixer, to: timePitch, format: nil)
        engine.connect(timePitch, to: engine.mainMixerNode, format: nil)
        timePitch.overlap = 8 // higher quality time stretching
        #if os(iOS)
        // .playback: plays with the ring/silent switch on silent, and in the background. Set once.
        Task.detached {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        }
        #endif
        observeAudioSystem()
        // Save a moment after changes (throttled, since the playhead changes many times a second).
        autosave = objectWillChange
            .throttle(for: .seconds(2), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.saveSongSettings() }
        refreshRecentSongs()
    }

    // MARK: Audio system events

    private func observeAudioSystem() {
        let center = NotificationCenter.default
        #if os(macOS)
        center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.saveSongSettings() }
        }
        #endif
        // The engine stops itself when the output device changes; keep our state in sync.
        center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
            Task { @MainActor in if self.isPlaying { self.pause() } }
        }
        #if os(iOS)
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = AVAudioSession.InterruptionOptions(
                rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            Task { @MainActor in self.handleInterruption(type: type, shouldResume: options.contains(.shouldResume)) }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.resumeStemSeparation() }
        }
        center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            // Headphones unplugged: pause instead of blasting through the speaker.
            if reason == .oldDeviceUnavailable {
                Task { @MainActor in if self.isPlaying { self.pause() } }
            }
        }
        #endif
    }

    #if os(iOS)
    private func handleInterruption(type: AVAudioSession.InterruptionType?, shouldResume: Bool) {
        switch type {
        case .began:
            isSessionActive = false // iOS deactivated it; play() activates it again
            resumeAfterInterruption = isPlaying
            if isPlaying { pause() }
        case .ended:
            if resumeAfterInterruption && shouldResume { play() }
            resumeAfterInterruption = false
        default:
            break
        }
    }
    #endif

    #if os(iOS)
    /// Activates the audio session without blocking the main thread; returns the error, if any.
    nonisolated private static func activateAudioSession() async -> Error? {
        if #available(iOS 27, *) {
            do {
                _ = try await AVAudioSession.sharedInstance().activate(options: [])
                return nil
            } catch {
                return error
            }
        }
        return await Task.detached {
            do {
                try AVAudioSession.sharedInstance().setActive(true)
                return nil
            } catch {
                return error
            }
        }.value
    }
    #endif

    // MARK: Loading

    /// Opens a song. `librarySong` is set when reopening a song from the library.
    func load(url: URL, librarySong: SongSettings? = nil) {
        saveSongSettings() // keep the previous song's state
        stopInternal()
        cancelStemSeparation()
        songID = nil
        songSettings = nil
        pendingBars = nil
        songTitleOverride = librarySong?.title
        rate = 1
        semitones = 0
        cents = 0
        if url != accessedURL {
            accessedURL?.stopAccessingSecurityScopedResource()
            // Needed for files from the picker; returns false (harmlessly) for files we can read anyway.
            accessedURL = url.startAccessingSecurityScopedResource() ? url : nil
        }
        do {
            let f = try AVAudioFile(forReading: url)
            setTracks([f])
            stems = []
            songMix = StemMix()
            soloedStems = []
            mixScope = .song
            fileURL = url
            duration = Double(f.length) / sampleRate
            currentTime = 0
            scheduleStartFrame = 0
            loopStart = nil
            loopEnd = nil
            loopEnabled = false
            otherLoops = []
            loopName = nil
            loopMix = nil
            waveform = []
            errorMessage = nil
            chordAnalysis = nil
            beatGrid = nil
            analysisProgress = 0
            // Waveform and analysis start once the song is identified (cached results or computed).
            loadMetadata(url: url, librarySong: librarySong)
        } catch {
            errorMessage = "Could not open \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// Uses the library's cached waveform and analysis when there are any, otherwise computes and caches them.
    private func loadWaveformAndAnalysis(url: URL, id: String) {
        if let peaks = SongLibrary.cachedWaveform(for: id) {
            waveform = peaks
        } else {
            computeWaveform(url: url, id: id)
        }
        if let cached = SongLibrary.cachedAnalysis(for: id) {
            chordAnalysis = cached.chords
            beatGrid = cached.beats
            analysisProgress = nil
            applyPendingBars()
        } else {
            analyzeSong(url: url, id: id)
        }
    }

    private func computeWaveform(url: URL, id: String) {
        Task.detached(priority: .userInitiated) {
            let seconds = (try? AVAudioFile(forReading: url)).map { Double($0.length) / $0.processingFormat.sampleRate } ?? 0
            let bins = max(1, Int(seconds * AudioPlayer.waveformPeaksPerSecond))
            let peaks = WaveformAnalyzer.peaks(url: url, bins: bins)
            await MainActor.run { [weak self] in
                guard let self, self.fileURL == url else { return }
                self.waveform = peaks
                if !peaks.isEmpty { SongLibrary.saveWaveform(peaks, for: id) }
            }
        }
    }

    private func analyzeSong(url: URL, id: String) {
        Task.detached(priority: .utility) {
            let result = try? SongAnalyzer.analyze(url: url) { p in
                Task { @MainActor in
                    if self.fileURL == url, self.analysisProgress != nil { self.analysisProgress = p }
                }
            }
            await MainActor.run {
                guard self.fileURL == url else { return }
                self.chordAnalysis = result?.chords
                self.beatGrid = result?.beats
                self.analysisProgress = nil
                self.applyPendingBars()
                if let result { SongLibrary.saveAnalysis(result, for: id) }
            }
        }
    }

    // MARK: Stem separation

    /// 0...1 while the song is being separated into instruments, nil otherwise.
    @Published private(set) var stemProgress: Double?
    private var stemTask: Task<Void, Never>?
    /// Identifies the running separation, so a cancelled one can't clear the state of a newer one.
    private var stemTaskID = UUID()

    /// Plays the song from its instruments: from the cache, or after separating it in the background.
    private func loadOrSeparateStems(url: URL, id: String) {
        cancelStemSeparation()
        if let cached = SongLibrary.cachedStems(for: id) {
            loadStems(cached)
            restoreMixer()
            return
        }
        let taskID = UUID()
        stemTaskID = taskID
        stemProgress = 0
        // Each separation writes to its own folder, so a cancelled one can't touch the next one's files.
        let folder = SongLibrary.cacheFolder.appendingPathComponent("\(id).stems-partial-\(taskID.uuidString)",
                                                                  isDirectory: true)
        stemTask = Task.detached(priority: .utility) {
            let finished: Bool
            do {
                _ = try StemSeparator.separate(url: url, into: folder) { p in
                    Task { @MainActor in if self.stemTaskID == taskID { self.stemProgress = p } }
                }
                try SongLibrary.finishStems(from: folder, for: id)
                finished = true
            } catch {
                // Cancelled (another song was opened) or failed, e.g. because iOS doesn't allow GPU work
                // in the background. It's tried again when the song is opened or the app becomes active.
                try? FileManager.default.removeItem(at: folder)
                finished = false
            }
            await MainActor.run {
                guard self.stemTaskID == taskID else { return }
                self.stemTask = nil
                self.stemProgress = nil
                if finished, self.songID == id, let stems = SongLibrary.cachedStems(for: id) {
                    self.loadStems(stems)
                    self.restoreMixer()
                }
            }
        }
    }

    private func cancelStemSeparation() {
        stemTask?.cancel()
        stemTask = nil
        stemTaskID = UUID()
        stemProgress = nil
    }

    /// Starts a separation that didn't finish (iOS stops GPU work in the background).
    private func resumeStemSeparation() {
        guard stemTask == nil, stems.isEmpty, let url = fileURL, let id = songID else { return }
        loadOrSeparateStems(url: url, id: id)
    }

    /// Reads title, artist and cover art, then looks the song up in the library.
    private func loadMetadata(url: URL, librarySong: SongSettings?) {
        artwork = nil
        Task {
            let asset = AVURLAsset(url: url)
            let items = (try? await asset.load(.commonMetadata)) ?? []
            var title: String?, artist: String?, artworkData: Data?
            for item in items {
                switch item.commonKey {
                case .commonKeyTitle? where title == nil: title = try? await item.load(.stringValue)
                case .commonKeyArtist? where artist == nil: artist = try? await item.load(.stringValue)
                case .commonKeyArtwork? where artworkData == nil: artworkData = try? await item.load(.dataValue)
                default: break
                }
            }
            guard fileURL == url else { return }
            if let artworkData {
                #if os(iOS)
                if let image = UIImage(data: artworkData) { artwork = Image(uiImage: image) }
                #else
                if let image = NSImage(data: artworkData) { artwork = Image(nsImage: image) }
                #endif
            }
            identifySong(url: url,
                         title: librarySong?.title ?? title ?? url.deletingPathExtension().lastPathComponent,
                         artist: librarySong?.artist ?? artist)
        }
    }

    // MARK: Song library

    /// Fingerprints the song (title, artist, duration); restores its settings if known,
    /// otherwise starts a new library entry. Either way, remembers where the audio is.
    private func identifySong(url: URL, title: String, artist: String?) {
        let id = SongLibrary.id(title: title, artist: artist, duration: duration)
        songTitleOverride = title
        var settings: SongSettings
        if let saved = SongLibrary.settings(for: id) {
            apply(saved)
            settings = saved
        } else {
            settings = SongSettings(title: title, artist: artist, duration: duration)
        }
        SongLibrary.rememberAudio(at: url, id: id, in: &settings)
        SongLibrary.save(settings, for: id)
        songSettings = settings
        songID = id
        SongLibrary.lastSongID = id
        SongLibrary.noteRecent(id)
        refreshRecentSongs()
        loadWaveformAndAnalysis(url: url, id: id)
        loadOrSeparateStems(url: url, id: id)
    }

    private func apply(_ saved: SongSettings) {
        rate = saved.rate
        semitones = saved.semitones
        cents = saved.cents
        visibleSeconds = saved.visibleSeconds
        if let a = saved.loopStart, let b = saved.loopEnd {
            loopStart = a
            loopEnd = b
            loopEnabled = saved.loopEnabled && hasValidLoop
        }
        otherLoops = saved.otherLoops ?? []
        loopName = saved.loopName
        loopMix = saved.loopMix
        seek(to: saved.position)
        if saved.beatsPerBar != nil || saved.downbeatOffset != nil {
            pendingBars = (saved.beatsPerBar, saved.downbeatOffset)
            applyPendingBars()
        }
    }

    private func applyPendingBars() {
        guard let bars = pendingBars, let grid = beatGrid else { return }
        beatGrid = grid.with(beatsPerBar: bars.beatsPerBar, downbeatOffset: bars.downbeatOffset)
        pendingBars = nil
    }

    /// Writes the current song's settings to the library. Called automatically.
    func saveSongSettings() {
        guard let id = songID, var settings = songSettings else { return }
        settings.rate = rate
        settings.semitones = semitones
        settings.cents = cents
        settings.loopStart = loopStart
        settings.loopEnd = loopEnd
        settings.loopEnabled = loopEnabled
        settings.otherLoops = otherLoops.isEmpty ? nil : otherLoops
        settings.loopName = loopName
        settings.loopMix = loopMix
        if let grid = beatGrid {
            settings.beatsPerBar = grid.beatsPerBar
            settings.downbeatOffset = grid.downbeatOffset
        }
        settings.position = isPlaying ? currentPosition() : currentTime
        settings.visibleSeconds = visibleSeconds
        // Only once the stems are loaded: before that, songMix is empty, not "nothing muted".
        if !stems.isEmpty {
            settings.mutedStems = songMix.muted.isEmpty ? nil : songMix.muted.sorted()
            let levels = songMix.volumes.filter { $0.value != 1 }
            settings.stemVolumes = levels.isEmpty ? nil : levels
        }
        guard settings != songSettings || !FileManager.default.fileExists(
            atPath: SongLibrary.folder.appendingPathComponent(id + ".json").path) else { return }
        songSettings = settings
        SongLibrary.save(settings, for: id)
    }

    /// Reopens the song that was open when the app was last used.
    /// The demo song shipped with the app (Design/make-demo-song.sh), so there's something to try right away.
    func openDemoSong() {
        guard let url = Bundle.main.url(forResource: "LargoDemo", withExtension: "m4a") else { return }
        load(url: url)
    }

    func restoreLastSong() {
        guard fileURL == nil, let id = SongLibrary.lastSongID,
              let saved = SongLibrary.settings(for: id) else { return }
        guard let url = SongLibrary.audioURL(of: saved) else { return } // moved or deleted: start empty
        load(url: url, librarySong: saved)
    }

    // MARK: Bars

    func setBeatsPerBar(_ n: Int) {
        guard let grid = beatGrid, n != grid.beatsPerBar else { return }
        // Keep the first downbeat where it is.
        beatGrid = grid.with(beatsPerBar: n, downbeatOffset: grid.downbeatOffset % n)
    }

    /// Moves every bar line by `beats` (fixes a misdetected downbeat).
    func shiftDownbeat(by beats: Int) {
        guard let grid = beatGrid else { return }
        beatGrid = grid.with(downbeatOffset: grid.downbeatOffset + beats)
    }

    // MARK: Song info

    /// Title from the song's tags (or the original file name); the library copy's file name is just an id.
    @Published private var songTitleOverride: String?

    var songTitle: String { songTitleOverride ?? fileURL?.deletingPathExtension().lastPathComponent ?? "Largo" }

    /// "C major · 120 BPM", following transpose and speed; empty until analysis finishes.
    var keyAndTempo: String {
        var parts: [String] = []
        if let key = displayKey { parts.append(key.name) }
        if let grid = beatGrid {
            let original = Int(grid.bpm.rounded())
            let playing = Int((grid.bpm * Double(rate)).rounded())
            parts.append(playing == original ? "\(original) BPM" : "\(playing) BPM (orig. \(original))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Chord display (follows the transpose setting)

    var displayKey: MusicalKey? { chordAnalysis?.key?.transposed(by: semitones) }

    private var useFlats: Bool { displayKey?.usesFlats ?? false }

    func displayName(of chord: Chord) -> String {
        chord.transposed(by: semitones).name(useFlats: useFlats)
    }

    // MARK: Transport

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        guard file != nil else { return }
        #if os(iOS)
        // The audio session has to be active first. Activating it can take a moment, so it happens
        // off the main thread (iOS warns otherwise), once, and playback starts when it's done.
        if !isSessionActive {
            guard !isActivatingSession else { return }
            isActivatingSession = true
            Task {
                let error = await Self.activateAudioSession()
                isActivatingSession = false
                if let error {
                    errorMessage = "Audio playback failed to start: \(error.localizedDescription)"
                } else {
                    isSessionActive = true
                    play()
                }
            }
            return
        }
        #endif
        do {
            if !engine.isRunning { try engine.start() }
        } catch {
            errorMessage = "Audio engine failed to start: \(error.localizedDescription)"
            return
        }
        if currentTime >= duration - 0.01 { currentTime = loopActive ? loopStart! : 0 }
        startPlayers(from: currentTime)
        isPlaying = true
        startTimer()
    }

    func pause() {
        updateCurrentTime()
        stopInternal()
        saveSongSettings()
    }

    func stop() {
        stopInternal()
        currentTime = loopActive ? loopStart! : 0
    }

    func seek(to time: Double) {
        let t = min(max(0, time), duration)
        currentTime = t
        if isPlaying { reschedule(from: t) }
    }

    func skip(by seconds: Double) { seek(to: currentPosition() + seconds) }

    /// Jump back to the loop start (or the beginning).
    func returnToStart() { seek(to: loopActive ? loopStart! : 0) }

    /// Jumps to the end of the song, where it stops. With a loop on, the loop starts over.
    func skipToEnd() {
        if loopActive {
            seek(to: loopStart!)
        } else {
            stopInternal()
            currentTime = duration
        }
    }

    // MARK: Scrubbing, fast forward and rewind

    private var scanTimer: Timer?
    private var resumeAfterScrub = false

    /// Starts moving the position by hand (dragging the waveform, or holding ⏪/⏩): playback
    /// pauses and continues from the new position in `endScrub`.
    func beginScrub() {
        resumeAfterScrub = isPlaying
        if isPlaying {
            updateCurrentTime()
            stopInternal()
        }
    }

    func scrub(to time: Double) {
        currentTime = min(max(0, time), duration)
    }

    func endScrub() {
        if resumeAfterScrub && currentTime < duration { play() }
        resumeAfterScrub = false
    }

    /// While the ⏪/⏩ button is held: the position moves silently (the waveform follows), faster
    /// after two seconds. Playback continues from there when the button is let go.
    func beginScan(forward: Bool) {
        guard scanTimer == nil else { return }
        beginScrub()
        let start = Date()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { _ in
            Task { @MainActor in
                let speed = Date().timeIntervalSince(start) < 2 ? 4.0 : 12.0 // song seconds per second
                self.scrub(to: self.currentTime + (forward ? speed : -speed) / 30)
            }
        }
        // .common: also fires while the Mac holds the mouse button down (event tracking mode).
        RunLoop.main.add(timer, forMode: .common)
        scanTimer = timer
    }

    func endScan() {
        scanTimer?.invalidate()
        scanTimer = nil
        endScrub()
    }

    // MARK: Loop editing

    func setLoopStartHere() {
        let t = currentPosition()
        loopStart = t
        if let b = loopEnd, b <= t { loopEnd = nil }
        loopChanged()
    }

    func setLoopEndHere() {
        let t = currentPosition()
        loopEnd = t
        if let a = loopStart, a >= t { loopStart = nil }
        if hasValidLoop { loopEnabled = true }
        loopChanged()
    }

    func setLoop(start: Double, end: Double) {
        loopStart = max(0, min(start, end))
        loopEnd = min(duration, max(start, end))
        loopEnabled = hasValidLoop
        loopChanged()
    }

    func clearLoop() {
        loopName = nil
        loopMix = nil
        loopStart = nil
        loopEnd = nil
        loopEnabled = false
        loopChanged()
    }

    /// A new loop becomes the active one; the previous active loop is kept as another loop.
    func addLoop(start: Double, end: Double) {
        keepActiveLoop()
        loopName = nil
        loopMix = nil
        setLoop(start: start, end: end)
    }

    /// Makes another loop the active one (and turns looping on); the previous active loop is kept.
    func activateLoop(_ loop: LoopRegion) {
        otherLoops.removeAll { $0.id == loop.id }
        keepActiveLoop()
        loopName = loop.name
        loopMix = loop.mix
        setLoop(start: loop.start, end: loop.end)
    }

    func deleteLoop(_ loop: LoopRegion) {
        otherLoops.removeAll { $0.id == loop.id }
    }

    /// Names the active loop (`loop` nil) or another one; an empty name goes back to "Loop 2"…
    func renameLoop(_ loop: LoopRegion?, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let newName = trimmed.isEmpty ? nil : trimmed
        if let loop, let i = otherLoops.firstIndex(where: { $0.id == loop.id }) {
            otherLoops[i].name = newName
        } else if loop == nil {
            loopName = newName
        }
    }

    /// 1, 2, 3… by position in the song, counting the active loop too; nil while there's only one.
    func loopNumber(start: Double) -> Int? {
        var starts = otherLoops.map(\.start)
        if let a = loopStart, hasValidLoop { starts.append(a) }
        guard starts.count > 1 else { return nil }
        return starts.sorted().firstIndex(of: start).map { $0 + 1 }
    }

    /// The loop's name, or "Loop" ("Loop 2" when there are several) if it has none. nil: the active loop.
    func loopTitle(_ loop: LoopRegion?) -> String {
        (loop == nil ? loopName : loop?.name)
            ?? loopNumber(start: loop?.start ?? loopStart ?? 0).map { "Loop \($0)" } ?? "Loop"
    }

    private func keepActiveLoop() {
        if let a = loopStart, let b = loopEnd, hasValidLoop {
            otherLoops.append(LoopRegion(start: a, end: b, name: loopName, mix: loopMix))
        }
    }

    private func loopChanged() {
        if isPlaying { reschedule() }
    }

    func resetPitchAndSpeed() {
        rate = 1
        semitones = 0
        cents = 0
    }

    // MARK: Scheduling

    private var loopActive: Bool { loopEnabled && hasValidLoop }

    /// Restart scheduling at `time`, or at the current playhead when nil.
    private func reschedule(from time: Double? = nil) {
        guard isPlaying else { return }
        let t = time ?? currentPosition()
        currentTime = t
        players.forEach { $0.stop() }
        startPlayers(from: t)
    }

    /// Starts the players and schedules the song from `time`, with all tracks on the same sample.
    private func startPlayers(from time: Double) {
        players.forEach { $0.play() }
        var startTime: AVAudioTime?
        if players.count > 1, let now = trackMixer.lastRenderTime {
            // Players started one after another have their own clocks. So pick one moment a little
            // ahead on the mixer's clock, which all of them share, and start each player there.
            // (play(at:) with a host time drifts apart: time-pitch changes how fast this part runs.)
            // 0.2 s ahead is more than one render cycle even with large buffers (locked screen) at 2×.
            startTime = AVAudioTime(sampleTime: now.sampleTime + AVAudioFramePosition(0.2 * sampleRate),
                                    atRate: sampleRate)
        }
        schedule(from: time, at: startTime)
    }

    private func schedule(from time: Double, at startTime: AVAudioTime?) {
        guard let file else { return }
        generation += 1
        let gen = generation
        var start = AVAudioFramePosition(time * sampleRate)
        // Each player's own time for the shared start (nil: right away).
        let when = players.map { player in startTime.flatMap { player.playerTime(forNodeTime: $0) } }
        scheduleStartSample = when.first??.sampleTime ?? 0
        defer {
            // The levels follow the same schedule (on the mixer's clock).
            let timeline = GainUnit.Timeline(startSample: startTime?.sampleTime ?? -1, startFrame: scheduleStartFrame,
                                             loopStart: scheduledLoop?.start ?? 0, loopEnd: scheduledLoop?.end ?? 0)
            gains.forEach { $0.unit.setTimeline(timeline) }
        }

        if loopActive, let a = loopStart, let b = loopEnd {
            let la = AVAudioFramePosition(a * sampleRate)
            let lb = min(AVAudioFramePosition(b * sampleRate), file.length)
            // Starting outside the loop jumps into it.
            if start < la || start >= lb { start = la }
            scheduleStartFrame = start
            scheduledLoop = (la, lb)
            for (index, (player, track)) in zip(players, files).enumerated() {
                track.framePosition = 0
                player.scheduleSegment(track, startingFrame: start,
                                       frameCount: AVAudioFrameCount(lb - start), at: when[index])
            }
            // Keep two loop passes queued; each finished pass queues another.
            enqueueLoopPass(gen: gen)
            enqueueLoopPass(gen: gen)
        } else {
            scheduleStartFrame = min(start, file.length)
            scheduledLoop = nil
            let remaining = file.length - scheduleStartFrame
            guard remaining > 0 else { return }
            let songEnded: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void = { _ in
                // The player lives as long as the app, so capturing it strongly is fine.
                Task { @MainActor in
                    guard self.generation == gen else { return }
                    self.stopInternal()
                    self.currentTime = self.duration
                }
            }
            for (index, (player, track)) in zip(players, files).enumerated() {
                let frames = AVAudioFrameCount(remaining)
                if index == 0 { // only the first track reports the end of the song
                    player.scheduleSegment(track, startingFrame: scheduleStartFrame, frameCount: frames,
                                           at: when[index], completionCallbackType: .dataPlayedBack,
                                           completionHandler: songEnded)
                } else {
                    player.scheduleSegment(track, startingFrame: scheduleStartFrame, frameCount: frames,
                                           at: when[index])
                }
            }
        }
    }

    private func enqueueLoopPass(gen: Int) {
        guard let loop = scheduledLoop, generation == gen else { return }
        let passConsumed: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void = { _ in
            Task { @MainActor in self.enqueueLoopPass(gen: gen) }
        }
        let frames = AVAudioFrameCount(loop.end - loop.start)
        for (index, (player, track)) in zip(players, files).enumerated() {
            if index == 0 { // the first track queues the next pass for all of them
                player.scheduleSegment(track, startingFrame: loop.start, frameCount: frames, at: nil,
                                       completionCallbackType: .dataConsumed, completionHandler: passConsumed)
            } else {
                player.scheduleSegment(track, startingFrame: loop.start, frameCount: frames, at: nil)
            }
        }
    }

    private func stopInternal() {
        generation += 1
        players.forEach { $0.stop() }
        isPlaying = false
        timer?.invalidate()
        timer = nil
    }

    /// Replaces the players with one per file. Time-pitch can't convert formats, so it runs in the
    /// first file's format; the track mixer converts the others, the main mixer converts for the device.
    private func setTracks(_ newFiles: [AVAudioFile]) {
        players.forEach { engine.detach($0) }
        gains.forEach { engine.detach($0.node) }
        files = newFiles
        players = newFiles.map { _ in AVAudioPlayerNode() }
        gains = newFiles.count > 1 ? newFiles.compactMap { _ in GainUnit.makeNode() } : []
        guard let format = newFiles.first?.processingFormat else { return }
        sampleRate = format.sampleRate
        engine.disconnectNodeOutput(trackMixer)
        engine.disconnectNodeOutput(timePitch)
        for (index, (player, track)) in zip(players, newFiles).enumerated() {
            engine.attach(player)
            var output: AVAudioNode = player
            if gains.indices.contains(index) {
                output = gains[index].node
                engine.attach(output)
                engine.connect(player, to: output, format: track.processingFormat)
            }
            engine.connect(output, to: trackMixer, fromBus: 0, toBus: trackMixer.nextAvailableInputBus,
                           format: track.processingFormat)
        }
        engine.connect(trackMixer, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
    }

    // MARK: Stems

    /// Plays the song from separate instrument tracks, which can then be muted.
    /// The stems must be as long as the song; playback continues where it was.
    func loadStems(_ tracks: [(name: String, url: URL)]) {
        let wasPlaying = isPlaying
        let position = currentPosition()
        do {
            let stemFiles = try tracks.map { try AVAudioFile(forReading: $0.url) }
            stopInternal()
            setTracks(stemFiles)
            stems = tracks.map(\.name)
            songMix = StemMix()
            soloedStems = []
            currentTime = position
            if wasPlaying { play() }
        } catch {
            errorMessage = "Could not open the instrument tracks: \(error.localizedDescription)"
        }
    }

    // MARK: Mixer

    /// The mix the mixer shows: the song's, or a loop's. A loop without its own mix shows the song's;
    /// the first change gives it its own.
    private var editedMix: StemMix {
        get { editedLoopMix ?? songMix }
        set {
            switch mixScope {
            case .activeLoop where hasValidLoop:
                loopMix = newValue
            case .loop(let id):
                if let i = otherLoops.firstIndex(where: { $0.id == id }) { otherLoops[i].mix = newValue }
            default:
                songMix = newValue
            }
        }
    }

    private var editedLoopMix: StemMix? {
        switch mixScope {
        case .song: nil
        case .activeLoop: hasValidLoop ? loopMix : nil
        case .loop(let id): otherLoops.first { $0.id == id }?.mix
        }
    }

    func isMuted(_ stem: String) -> Bool { editedMix.muted.contains(stem) }

    func toggleMute(_ stem: String) {
        if editedMix.muted.remove(stem) == nil { editedMix.muted.insert(stem) }
    }

    func volume(of stem: String) -> Float { editedMix.volume(of: stem) }

    func setVolume(_ volume: Float, of stem: String) {
        editedMix.volumes[stem] = min(max(volume, 0), 1)
    }

    /// Solo is exclusive: soloing an instrument ends the solo of the previous one.
    func toggleSolo(_ stem: String) {
        soloedStems = soloedStems.contains(stem) ? [] : [stem]
    }

    /// Whether the instrument can be heard: not muted, and soloed if anything is.
    func isAudible(_ stem: String) -> Bool {
        !isMuted(stem) && (soloedStems.isEmpty || soloedStems.contains(stem)) && volume(of: stem) > 0
    }

    /// Whether the song differs from the original anywhere (something muted, soloed or turned down).
    var isMixed: Bool {
        !songMix.isOriginal || !soloedStems.isEmpty || loopMix != nil || otherLoops.contains { $0.mix != nil }
    }

    /// Whether there's something to reset in the mix the mixer shows.
    var canResetMixer: Bool {
        !soloedStems.isEmpty || (mixScope == .song ? !songMix.isOriginal : editedLoopMix != nil)
    }

    /// The song: back to the original. A loop: back to the song's mix.
    func resetMixer() {
        soloedStems = []
        switch mixScope {
        case .song: songMix = StemMix()
        case .activeLoop: loopMix = nil
        case .loop(let id):
            if let i = otherLoops.firstIndex(where: { $0.id == id }) { otherLoops[i].mix = nil }
        }
    }

    /// What the mixer can show: the song and its loops, in the order they're played.
    var mixScopes: [(scope: MixScope, title: String, hasOwnMix: Bool)] {
        var loops = otherLoops.map { (start: $0.start, item: (MixScope.loop($0.id), loopTitle($0), $0.mix != nil)) }
        if let a = loopStart, hasValidLoop {
            loops.append((a, (.activeLoop, loopTitle(nil), loopMix != nil)))
        }
        return [(.song, "Whole Song", false)] + loops.sorted { $0.start < $1.start }.map(\.item)
    }

    /// Opening the mixer shows the mix that's being heard.
    func showCurrentMix() {
        let t = currentPosition()
        if let a = loopStart, let b = loopEnd, loopMix != nil, t >= a, t < b {
            mixScope = .activeLoop
        } else if let loop = mixedLoops.first(where: { t >= $0.start && t < $0.end }) {
            mixScope = .loop(loop.id)
        } else {
            mixScope = .song
        }
    }

    /// Shows a loop's mix and goes there, so changes can be heard.
    func selectMix(_ scope: MixScope) {
        mixScope = scope
        let t = currentPosition()
        switch scope {
        case .song:
            break
        case .activeLoop:
            if let a = loopStart, let b = loopEnd, t < a || t >= b { seek(to: a) }
        case .loop(let id):
            guard let loop = otherLoops.first(where: { $0.id == id }) else { return }
            if loopEnabled { // another loop is being repeated: repeat this one instead
                activateLoop(loop)
                mixScope = .activeLoop
            }
            if t < loop.start || t >= loop.end { seek(to: loop.start) }
        }
    }

    /// The other loops with their own mix. Where they overlap, the shortest one counts.
    private var mixedLoops: [LoopRegion] {
        otherLoops.filter { $0.mix != nil }.sorted { $0.end - $0.start < $1.end - $1.start }
    }

    /// Which mix plays where. The active loop comes first where loops overlap.
    private var mixPlan: MixPlan {
        var regions = mixedLoops.map { MixPlan.Region(start: $0.start, end: $0.end, mix: $0.mix!) }
        if let a = loopStart, let b = loopEnd, let mix = loopMix {
            regions.insert(.init(start: a, end: b, mix: mix), at: 0)
        }
        return MixPlan(song: songMix, regions: regions, soloed: soloedStems)
    }

    // MARK: Playalong

    /// The song or a loop the way it plays now (speed, key, mixes, solo), for `PlayalongExporter`.
    /// nil: there's no song, or the loop is gone.
    func playalong(of scope: MixScope, repeats: Int) -> Playalong? {
        guard let fileURL, !files.isEmpty else { return nil }
        var plan = mixPlan
        var (start, end) = (0.0, duration)
        var loop: LoopRegion?
        switch scope {
        case .song:
            break
        case .activeLoop:
            guard let a = loopStart, let b = loopEnd, hasValidLoop else { return nil }
            (start, end) = (a, b)
        case .loop(let id):
            guard let region = otherLoops.first(where: { $0.id == id }) else { return nil }
            (start, end) = (region.start, region.end)
            loop = region
            // As if it were the active loop: its mix comes first where loops overlap.
            if let mix = region.mix { plan.regions.insert(.init(start: start, end: end, mix: mix), at: 0) }
        }

        var changes = ["Playalong"]
        if rate != 1 { changes.append("\(Int((rate * 100).rounded()))%") }
        if semitones != 0 { changes.append(semitones > 0 ? "+\(semitones)" : "\(semitones)") }
        let part = scope == .song ? "" : " – " + loopTitle(loop)
        return Playalong(tracks: files.map(\.url), stems: stems, plan: plan, start: start, end: end,
                         repeats: scope == .song ? 1 : max(1, repeats), rate: rate,
                         pitch: Float(semitones * 100 + cents),
                         title: "\(songTitle)\(part) (\(changes.joined(separator: ", ")))",
                         artist: songSettings?.artist, song: fileURL)
    }

    /// The song's saved mix, applied once its stems are loaded.
    private func restoreMixer() {
        songMix = StemMix(muted: Set(songSettings?.mutedStems ?? []).intersection(stems),
                          volumes: (songSettings?.stemVolumes ?? [:]).filter { stems.contains($0.key) })
    }

    private func applyMix() {
        guard !gains.isEmpty else { return }
        let plan = mixPlan
        for (stem, gain) in zip(stems, gains) {
            gain.unit.setPoints(plan.gainPoints(for: stem, sampleRate: sampleRate))
        }
    }

    // MARK: Position

    /// Current playhead position in seconds, derived from the player's sample clock.
    func currentPosition() -> Double {
        guard isPlaying, let player = players.first,
              let nodeTime = player.lastRenderTime,
              let playerTime = player.playerTime(forNodeTime: nodeTime) else { return currentTime }
        let elapsed = max(0, playerTime.sampleTime - scheduleStartSample)
        let frame: AVAudioFramePosition
        if let loop = scheduledLoop {
            let first = loop.end - scheduleStartFrame
            if elapsed < first {
                frame = scheduleStartFrame + elapsed
            } else {
                frame = loop.start + (elapsed - first) % max(1, loop.end - loop.start)
            }
        } else {
            frame = scheduleStartFrame + elapsed
        }
        return min(Double(frame) / sampleRate, duration)
    }

    private func updateCurrentTime() { currentTime = currentPosition() }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { _ in
            Task { @MainActor in self.updateCurrentTime() }
        }
    }

    private func applyPitch() {
        timePitch.pitch = Float(semitones * 100 + cents)
    }

    // MARK: Recent songs

    /// Rebuilds the "Open Recent" menu from the stored list of song IDs (newest first).
    /// Call it whenever that list changes.
    func refreshRecentSongs() {
        // compactMap: turn each ID into a RecentSong, and drop IDs whose
        // settings file no longer exists (map would keep them as nil).
        recentSongs = SongLibrary.recentSongIDs.compactMap { id in
            // settings(for:) returns nil for unknown songs; .map only runs the closure
            // if there are settings, and passes them in as $0.
            SongLibrary.settings(for: id).map { RecentSong(id: id, title: $0.title, artist: $0.artist) }
        }
    }

    /// Opens a song from the "Open Recent" menu, with its saved speed, key, loop and position.
    func openRecentSong(_ id: String) {
        // The song's settings say where its audio is (a bookmark to the original file).
        guard let saved = SongLibrary.settings(for: id) else { return }
        // nil means the file is gone (deleted, or on a disk or cloud folder that isn't available).
        // Unlike at launch, the user picked this song, so tell them why nothing happens.
        guard let url = SongLibrary.audioURL(of: saved) else {
            errorMessage = "“\(saved.title)” can't be found. It may have been deleted – please open it again."
            return
        }
        // librarySong: reuse the saved title/artist, so the song keeps the same ID
        // and its settings (load re-identifies the song from these).
        load(url: url, librarySong: saved)
    }

    /// Empties the "Open Recent" menu. The songs' settings stay in the library, so
    /// opening one of them again still restores its loops and speed.
    func clearRecentSongs() {
        SongLibrary.recentSongIDs = []
        // Publish the empty list so the menu updates right away.
        refreshRecentSongs()
    }
}

#if DEBUG
extension AudioPlayer {
    /// Fills in state without loading audio, for SwiftUI previews. See `Previews.swift`.
    func loadPreviewState(url: URL?, duration: Double, currentTime: Double, waveform: [Float],
                          chords: ChordAnalysis?, beats: BeatGrid?, analysisProgress: Double? = nil) {
        fileURL = url
        self.duration = duration
        self.currentTime = currentTime
        self.waveform = waveform
        chordAnalysis = chords
        beatGrid = beats
        self.analysisProgress = analysisProgress
    }
}
#endif
