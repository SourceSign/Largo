import Foundation
import CryptoKit
import LargoCore

/// Everything Largo remembers about a song. Stored as JSON in the song library.
struct SongSettings: Codable, Equatable {
    var version = 1
    var title: String
    var artist: String?
    var duration: Double
    /// A bookmark to the original file, so songs don't have to be copied. (Security-scoped on the Mac.)
    var bookmark: Data?
    /// iPhone/iPad: the library's own copy of the audio, relative to `SongLibrary.folder`. Only for
    /// files dropped onto Largo (which are lent as a temporary copy) and songs opened in Largo 1.0.
    var audioFile: String?
    /// A song shipped with the app (the demo), by file name: the app's location changes with updates.
    var bundledFile: String?

    var rate: Float = 1
    var semitones = 0
    var cents = 0
    var loopStart: Double?
    var loopEnd: Double?
    var loopEnabled = false
    var loopName: String?
    /// The active loop's own mix (nil: it plays with the song's).
    var loopMix: StemMix?
    /// Further loops besides the one above, which is the active one.
    var otherLoops: [LoopRegion]?
    /// Time signature and bar-line position (as detected, or as corrected by the user).
    var beatsPerBar: Int?
    var downbeatOffset: Int?
    var position: Double = 0
    var visibleSeconds: Double = 12
    /// Instruments the user muted, and the levels of the others (see AudioPlayer.songMix).
    var mutedStems: [String]?
    var stemVolumes: [String: Float]?
}

/// A loop that isn't the active one (see AudioPlayer.otherLoops).
struct LoopRegion: Codable, Equatable, Identifiable {
    var id = UUID()
    var start: Double
    var end: Double
    /// Set by the user ("Chorus"); nil shows "Loop 1", "Loop 2"…
    var name: String?
    /// The loop's own mix (nil: it plays with the song's).
    var mix: StemMix?
}

/// Songs Largo has opened, with their settings, in the app's own storage:
///
///     Application Support/Songs/<id>.json       settings
///     Application Support/Songs/<id>.mp3        iPhone/iPad, dropped files only: copy of the audio
///     Caches/Songs/<id>.waveform                cached waveform peaks (raw Float32)
///     Caches/Songs/<id>.analysis-v1.json        cached chords, key and beats
///     Caches/Songs/<id>.stems-v1/<stem>.m4a     instruments separated by StemSeparator
///
/// The caches can be recomputed, so they live in Caches: the system may clear it when space
/// runs low, and it isn't backed up. Missing cache files are simply computed again.
///
/// A song's id is a fingerprint of title, artist and duration (to the second), so the same
/// song opened again from anywhere gets its settings back. Unknown songs simply start fresh.
enum SongLibrary {
    static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Songs", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    nonisolated static let cacheFolder: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Songs", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static func id(title: String, artist: String?, duration: Double) -> String {
        let fingerprint = [title.lowercased(), (artist ?? "").lowercased(), String(Int(duration.rounded()))]
            .joined(separator: "|")
        // Hashed so it's a safe file name whatever characters the title contains.
        return SHA256.hash(data: Data(fingerprint.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func settings(for id: String) -> SongSettings? {
        guard let data = try? Data(contentsOf: settingsURL(id)) else { return nil }
        return try? JSONDecoder().decode(SongSettings.self, from: data)
    }

    static func save(_ settings: SongSettings, for id: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(settings) else { return }
        try? data.write(to: settingsURL(id), options: .atomic)
    }

    /// Remembers where the song's audio is, so it can be reopened after a restart: a bookmark to
    /// the original file (it keeps working when the file is moved or renamed). Songs aren't copied,
    /// except files dropped onto Largo on iPhone/iPad, which iOS only lends as a temporary copy.
    static func rememberAudio(at url: URL, id: String, in settings: inout SongSettings) {
        if url.resolvingSymlinksInPath().path.hasPrefix(Bundle.main.bundleURL.resolvingSymlinksInPath().path) {
            settings.bundledFile = url.lastPathComponent
            removeCopy(in: &settings)
            return
        }
        #if os(iOS)
        let path = url.resolvingSymlinksInPath().path
        if path.hasPrefix(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path) {
            settings.audioFile = importAudio(from: url, id: id) // dropped: the original isn't reachable
            return
        }
        if url.deletingLastPathComponent().resolvingSymlinksInPath() == folder.resolvingSymlinksInPath() {
            return // reopened from the library's own copy: nothing new to remember
        }
        #endif
        do {
            settings.bookmark = try url.bookmarkData(options: bookmarkOptions, includingResourceValuesForKeys: nil,
                                                     relativeTo: nil)
            removeCopy(in: &settings)
        } catch {
            print("Could not create a bookmark for \(url.lastPathComponent): \(error)")
        }
    }

    /// The original can be found again, so a copy from Largo 1.0 isn't needed anymore.
    private static func removeCopy(in settings: inout SongSettings) {
        guard let name = settings.audioFile else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        settings.audioFile = nil
    }

    #if os(macOS)
    // Largo only has read access to user-selected files, and a security-scoped bookmark
    // can't promise more than that: without .securityScopeAllowOnlyReadAccess, creating it fails.
    private static let bookmarkOptions: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
    private static let resolveOptions: URL.BookmarkResolutionOptions = .withSecurityScope
    #else
    // iOS bookmarks of files picked in the Files app keep access to them without extra options.
    private static let bookmarkOptions: URL.BookmarkCreationOptions = []
    private static let resolveOptions: URL.BookmarkResolutionOptions = []
    #endif

    /// Where to reopen the song from, or nil if the audio is gone (deleted, or on a disk or in a
    /// cloud folder that isn't available).
    static func audioURL(of settings: SongSettings) -> URL? {
        if let name = settings.bundledFile {
            return Bundle.main.url(forResource: (name as NSString).deletingPathExtension,
                                   withExtension: (name as NSString).pathExtension)
        }
        if let bookmark = settings.bookmark {
            var isStale = false // a fresh bookmark is saved whenever the song is opened
            if let url = try? URL(resolvingBookmarkData: bookmark, options: resolveOptions, relativeTo: nil,
                                  bookmarkDataIsStale: &isStale) {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                if FileManager.default.fileExists(atPath: url.path) { return url }
            }
        }
        #if os(iOS)
        if let name = settings.audioFile {
            let url = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        #endif
        return nil
    }

    #if os(iOS)
    /// Copies the audio into the library unless it's already there. Returns the copy's file name.
    private static func importAudio(from source: URL, id: String) -> String {
        let name = id + "." + (source.pathExtension.isEmpty ? "audio" : source.pathExtension.lowercased())
        let destination = folder.appendingPathComponent(name)
        if source.standardizedFileURL != destination.standardizedFileURL,
           !FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.copyItem(at: source, to: destination)
        }
        return name
    }
    #endif

    // MARK: Analysis cache

    /// Bump when chord/beat detection or the waveform changes, so old results are recomputed.
    static let analysisVersion = 1

    static func cachedWaveform(for id: String) -> [Float]? {
        guard let data = try? Data(contentsOf: waveformURL(id)), !data.isEmpty,
              data.count % MemoryLayout<Float>.size == 0 else { return nil }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    static func saveWaveform(_ peaks: [Float], for id: String) {
        let data = peaks.withUnsafeBufferPointer { Data(buffer: $0) }
        try? data.write(to: waveformURL(id), options: .atomic)
    }

    static func cachedAnalysis(for id: String) -> SongAnalysis? {
        guard let data = try? Data(contentsOf: analysisURL(id)) else { return nil }
        return try? JSONDecoder().decode(SongAnalysis.self, from: data)
    }

    static func saveAnalysis(_ analysis: SongAnalysis, for id: String) {
        guard let data = try? JSONEncoder().encode(analysis) else { return }
        try? data.write(to: analysisURL(id), options: .atomic)
    }

    // MARK: Stems cache

    /// Bump when the separation model or its output changes, so old stems are separated again.
    nonisolated static let stemsVersion = 1
    /// Waveform, analysis and stems (about 35 MB per song) are kept only for the recently opened
    /// songs; for older ones they're computed again when the song is opened.
    static let maxSongsWithCaches = maxRecentSongs

    nonisolated static func stemsFolder(for id: String) -> URL {
        cacheFolder.appendingPathComponent("\(id).stems-v\(stemsVersion)", isDirectory: true)
    }

    /// The song's separated instruments, or nil if it hasn't been separated (completely) yet.
    static func cachedStems(for id: String) -> [(name: String, url: URL)]? {
        let files = (try? FileManager.default.contentsOfDirectory(at: stemsFolder(for: id), includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == StemSeparator.fileExtension } ?? []
        guard !files.isEmpty else { return nil }
        return files.map { ($0.deletingPathExtension().lastPathComponent, $0) }
    }

    /// Moves a finished separation into place. Separations write to a folder of their own first, so
    /// one that was interrupted is never mistaken for a finished one.
    nonisolated static func finishStems(from partialFolder: URL, for id: String) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: stemsFolder(for: id))
        try fm.moveItem(at: partialFolder, to: stemsFolder(for: id))
    }

    private static func waveformURL(_ id: String) -> URL {
        cacheFolder.appendingPathComponent("\(id).waveform")
    }

    private static func analysisURL(_ id: String) -> URL {
        cacheFolder.appendingPathComponent("\(id).analysis-v\(analysisVersion).json")
    }

    /// Run at launch: deletes the waveform, analysis and stems of songs that aren't among the recent
    /// ones, results from an older detection version or model, and separations that never finished.
    /// Also moves cache files from where earlier builds kept them (next to the settings) into Caches.
    static func cleanUpCaches() {
        let fm = FileManager.default
        let keep = Set(recentSongIDs.prefix(maxSongsWithCaches))
        let currentAnalysis = ".analysis-v\(analysisVersion).json"
        let currentStems = ".stems-v\(stemsVersion)"
        for oldFolder in [folder, cacheFolder] {
            for name in (try? fm.contentsOfDirectory(atPath: oldFolder.path)) ?? [] {
                let file = oldFolder.appendingPathComponent(name)
                let isStems = name.contains(".stems-")
                let isAnalysis = name.contains(".analysis-v")
                guard isStems || isAnalysis || name.hasSuffix(".waveform") else { continue } // settings, audio
                let id = String(name.prefix { $0 != "." })
                let outdated = (isStems && !name.hasSuffix(currentStems))
                    || (isAnalysis && !name.hasSuffix(currentAnalysis))
                if outdated || !keep.contains(id) {
                    try? fm.removeItem(at: file)
                } else if oldFolder == folder {
                    let destination = cacheFolder.appendingPathComponent(name)
                    if fm.fileExists(atPath: destination.path) {
                        try? fm.removeItem(at: file)
                    } else {
                        try? fm.moveItem(at: file, to: destination)
                    }
                }
            }
        }
    }

    // MARK: Recent songs

    static let maxRecentSongs = 10

    /// IDs of recently opened songs, newest first.
    static var recentSongIDs: [String] {
        get { UserDefaults.standard.stringArray(forKey: "recentSongIDs") ?? [] }
        set { UserDefaults.standard.set(Array(newValue.prefix(maxRecentSongs)), forKey: "recentSongIDs") }
    }

    /// Moves a song to the top of the list (or adds it).
    static func noteRecent(_ id: String) {
        recentSongIDs = [id] + recentSongIDs.filter { $0 != id }
    }

    /// The song that was open last, reopened at launch.
    static var lastSongID: String? {
        get { UserDefaults.standard.string(forKey: "lastSongID") }
        set { UserDefaults.standard.set(newValue, forKey: "lastSongID") }
    }

    private static func settingsURL(_ id: String) -> URL {
        folder.appendingPathComponent(id + ".json")
    }
}
