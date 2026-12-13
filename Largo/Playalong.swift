import AVFoundation

/// What to export as a playalong: the song or one of its loops, with the speed, key and mixes it's
/// practiced with.
nonisolated struct Playalong: Sendable {
    /// The instruments, or just the song while it isn't separated.
    var tracks: [URL]
    /// The instruments' names, in the same order (empty: the song as one track).
    var stems: [String]
    var plan: MixPlan
    /// Seconds of the song.
    var start: Double
    var end: Double
    /// How often a loop is played.
    var repeats = 1
    var rate: Float = 1
    /// Key and fine tuning, in cents.
    var pitch: Float = 0

    // Tags and the file's name.
    var title: String
    var artist: String?
    /// The original, for its cover art.
    var song: URL

    /// Length of the finished file in seconds.
    var duration: Double { (end - start) * Double(repeats) / Double(rate) }
}

/// Writes a playalong as an AAC file, faster than it plays. The audio runs through the same units as
/// in `AudioPlayer` (players → `GainUnit` → mixer → time-pitch), so it sounds the same.
nonisolated enum PlayalongExporter {
    /// M4A, not MP3: Apple's systems have no MP3 encoder, and M4A plays everywhere MP3 does.
    static let fileExtension = "m4a"
    private static let bitRate = 256_000

    /// Emptied before every export: the finished file is only needed until it's shared or saved.
    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Playalongs", isDirectory: true)

    /// Returns the finished file. Throws `CancellationError` when the task is cancelled.
    static func export(_ playalong: Playalong, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = playalong.title.map { "/:\\".contains($0) ? "-" : String($0) }.joined()
        // File names can have 255 bytes.
        let result = folder.appendingPathComponent(String(name.prefix(80)) + "." + fileExtension)
        let untagged = folder.appendingPathComponent("untagged." + fileExtension)
        try render(playalong, to: untagged, progress: progress)
        try await tag(untagged, as: result, playalong)
        try? fm.removeItem(at: untagged)
        return result
    }

    // MARK: Audio

    private static func render(_ playalong: Playalong, to url: URL, progress: (Double) -> Void) throws {
        let files = try playalong.tracks.map { try AVAudioFile(forReading: $0) }
        guard let song = files.first else { throw CocoaError(.fileNoSuchFile) }
        let trackFormat = song.processingFormat
        let sampleRate = trackFormat.sampleRate
        // AAC goes up to 48 kHz, and below 44.1 kHz it doesn't allow this bit rate.
        let output = AVAudioFormat(standardFormatWithSampleRate: min(max(sampleRate, 44_100), 48_000), channels: 2)!
        let maxFrames: AVAudioFrameCount = 4096

        let first = AVAudioFramePosition(playalong.start * sampleRate)
        let last = min(AVAudioFramePosition(playalong.end * sampleRate), song.length)
        guard last > first else { throw CocoaError(.fileReadCorruptFile) }

        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: output, maximumFrameCount: maxFrames)
        let trackMixer = AVAudioMixerNode()
        engine.attach(trackMixer)
        // At the original speed and key the sound stays untouched.
        let isStretched = playalong.rate != 1 || playalong.pitch != 0
        if isStretched {
            let timePitch = AVAudioUnitTimePitch()
            timePitch.overlap = 8 // as in AudioPlayer
            timePitch.rate = playalong.rate
            timePitch.pitch = playalong.pitch
            engine.attach(timePitch)
            engine.connect(trackMixer, to: timePitch, format: trackFormat)
            engine.connect(timePitch, to: engine.mainMixerNode, format: trackFormat)
        } else {
            engine.connect(trackMixer, to: engine.mainMixerNode, format: trackFormat)
        }

        // Start a moment in, so the fades to the first gains are over by then; it's cut off below.
        let lead = AVAudioFramePosition(sampleRate / 10)
        let timeline = GainUnit.Timeline(startSample: lead, startFrame: first,
                                         loopStart: playalong.repeats > 1 ? first : 0,
                                         loopEnd: playalong.repeats > 1 ? last : 0)
        var players: [AVAudioPlayerNode] = []
        for (index, file) in files.enumerated() {
            let player = AVAudioPlayerNode()
            engine.attach(player)
            var source: AVAudioNode = player
            if playalong.stems.indices.contains(index) {
                guard let (node, unit) = GainUnit.makeNode() else { throw CocoaError(.featureUnsupported) }
                unit.setPoints(playalong.plan.gainPoints(for: playalong.stems[index], sampleRate: sampleRate))
                unit.setTimeline(timeline)
                engine.attach(node)
                engine.connect(player, to: node, format: file.processingFormat)
                source = node
            }
            engine.connect(source, to: trackMixer, fromBus: 0, toBus: trackMixer.nextAvailableInputBus,
                           format: file.processingFormat)
            players.append(player)
        }
        try engine.start()
        defer {
            players.forEach { $0.stop() }
            engine.stop()
        }
        for (player, file) in zip(players, files) {
            for pass in 0..<playalong.repeats {
                player.scheduleSegment(file, startingFrame: first, frameCount: AVAudioFrameCount(last - first),
                                       at: pass == 0 ? AVAudioTime(sampleTime: lead, atRate: sampleRate) : nil)
            }
            player.play()
        }

        let outputPerFrame = output.sampleRate / sampleRate / Double(playalong.rate)
        var skip = Int((Double(lead) * outputPerFrame
            + (isStretched ? timePitchDelay(rate: Double(playalong.rate)) * output.sampleRate / sampleRate : 0)).rounded())
        let total = Int((Double(last - first) * Double(playalong.repeats) * outputPerFrame).rounded())

        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: output.sampleRate,
                                       AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: bitRate]
        // Closed (and its header written) when it goes out of scope at the end.
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: maxFrames)!
        var written = 0
        while written < total {
            try Task.checkCancellation()
            // What comes before the start is rendered in pieces of its own and dropped.
            let isSkipping = skip > 0
            let frames = min(Int(maxFrames), isSkipping ? skip : total - written)
            guard try engine.renderOffline(AVAudioFrameCount(frames), to: buffer) == .success, buffer.frameLength > 0 else {
                throw CocoaError(.fileReadUnknown)
            }
            if isSkipping {
                skip -= Int(buffer.frameLength)
            } else {
                try file.write(from: buffer)
                written += Int(buffer.frameLength)
                progress(Double(written) / Double(total))
            }
        }
    }

    /// Frames by which `AVAudioUnitTimePitch` is late at its output (measured with an overlap of 8; it
    /// reports no latency itself). Within about 5 ms.
    private static func timePitchDelay(rate: Double) -> Double {
        let stretch = 1 / rate
        return stretch <= 2 ? 460 + 3640 * stretch : 7740 + 2355 * (stretch - 2)
    }

    // MARK: Tags

    /// Copies the file with title, artist and cover art, so it looks right in a music app.
    private static func tag(_ source: URL, as destination: URL, _ playalong: Playalong) async throws {
        var metadata = [item(.commonIdentifierTitle, playalong.title as NSString)]
        if let artist = playalong.artist { metadata.append(item(.commonIdentifierArtist, artist as NSString)) }
        let original = (try? await AVURLAsset(url: playalong.song).load(.commonMetadata)) ?? []
        if let artwork = AVMetadataItem.metadataItems(from: original, filteredByIdentifier: .commonIdentifierArtwork).first,
           let data = try? await artwork.load(.dataValue) {
            let isPNG = data.starts(with: [0x89, 0x50, 0x4E, 0x47])
            metadata.append(item(.commonIdentifierArtwork, data as NSData,
                                 type: (isPNG ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG) as String))
        }
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough)
        else { throw CocoaError(.featureUnsupported) }
        session.outputURL = destination
        session.outputFileType = .m4a
        session.metadata = metadata
        await session.export()
        try Task.checkCancellation()
        if session.status != .completed { throw session.error ?? CocoaError(.fileWriteUnknown) }
    }

    private static func item(_ id: AVMetadataIdentifier, _ value: NSCopying & NSObjectProtocol, type: String? = nil) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = id
        item.value = value
        item.dataType = type
        return item
    }
}
