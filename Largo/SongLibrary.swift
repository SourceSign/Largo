import Foundation
import CryptoKit
import LargoCore

/// Everything Largo remembers about a song. Stored as JSON in the song library.
struct SongSettings: Codable, Equatable {
    var version = 1
    var title: String
    var artist: String?
    var duration: Double
    /// iPhone/iPad: the library's own copy of the audio, relative to `SongLibrary.folder`.
    var audioFile: String?
    /// Mac: a security-scoped bookmark to the original file (songs aren't copied on the Mac).
    var bookmark: Data?

    var rate: Float = 1
    var semitones = 0
    var cents = 0
    var loopStart: Double?
    var loopEnd: Double?
    var loopEnabled = false
    var loopName: String?
    /// Further loops besides the one above, which is the active one.
    var otherLoops: [LoopRegion]?
    /// Time signature and bar-line position (as detected, or as corrected by the user).
    var beatsPerBar: Int?
    var downbeatOffset: Int?
    var position: Double = 0
    var visibleSeconds: Double = 12
    /// Instruments the user muted, and the levels of the others (see AudioPlayer.mutedStems).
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
}

/// Songs Largo has opened, with their settings, in the app's own storage:
///
///     Application Support/Songs/<id>.json       settings
///     Application Support/Songs/<id>.mp3        iPhone/iPad only: copy of the audio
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

    /// Remembers where the song's audio is, so it can be reopened after a restart.
    /// iPhone/iPad copy it into the library, since permission to read a file from the Files app
    /// doesn't last. The Mac keeps a bookmark to the original file instead of a copy.
    static func rememberAudio(at url: URL, id: String, in settings: inout SongSettings) {
        #if os(macOS)
        // Largo only has read access to user-selected files, and a security-scoped bookmark
        // can't promise more than that: without .securityScopeAllowOnlyReadAccess, creating it fails.
        do {
            settings.bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                     includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            print("Could not create a bookmark for \(url.lastPathComponent): \(error)")
        }
        #else
        settings.audioFile = importAudio(from: url, id: id)
        #endif
    }

    /// Where to reopen the song from, or nil if the audio is gone (Mac: moved to another disk or deleted).
    static func audioURL(of settings: SongSettings) -> URL? {
        #if os(macOS)
        guard let bookmark = settings.bookmark else { return nil }
        var isStale = false // a fresh bookmark is saved whenever the song is opened
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope,
                                 relativeTo: nil, bookmarkDataIsStale: &isStale) else { return nil }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
        #else
        guard let name = settings.audioFile else { return nil }
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
        #endif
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
    /// Stems are big (about 30 MB per song), so they're kept only for the recently opened songs.
    static let maxSongsWithStems = maxRecentSongs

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

    /// Run at launch: deletes analysis results from older detection versions, stems of songs that
    /// aren't among the recent ones (or from an older model, or never finished), and moves cache
    /// files from where earlier builds kept them (next to the settings) into the Caches folder.
    static func cleanUpCaches() {
        let fm = FileManager.default
        let current = ".analysis-v\(analysisVersion).json"
        let keepStems = Set(recentSongIDs.prefix(maxSongsWithStems).map { "\($0).stems-v\(stemsVersion)" })
        for oldFolder in [folder, cacheFolder] {
            for name in (try? fm.contentsOfDirectory(atPath: oldFolder.path)) ?? [] {
                let file = oldFolder.appendingPathComponent(name)
                let isAnalysis = name.contains(".analysis-v")
                if name.contains(".stems-") {
                    if !keepStems.contains(name) { try? fm.removeItem(at: file) }
                } else if isAnalysis && !name.hasSuffix(current) {
                    try? fm.removeItem(at: file) // outdated detection version
                } else if oldFolder == folder && (isAnalysis || name.hasSuffix(".waveform")) {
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
