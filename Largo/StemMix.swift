import Foundation

/// The mixer's settings: muted instruments and the levels of the others. The song has one, and each
/// loop can have its own.
nonisolated struct StemMix: Codable, Equatable, Sendable {
    var muted: Set<String> = []
    /// Level of each instrument, 0...1 (missing: 1). Muting keeps the level, like on a mixing desk.
    var volumes: [String: Float] = [:]

    func volume(of stem: String) -> Float { volumes[stem] ?? 1 }

    /// Whether the song sounds like the original.
    var isOriginal: Bool { muted.isEmpty && !volumes.values.contains { $0 != 1 } }
}

/// Which mix applies where in the song: a loop's own mix inside that loop (whether or not playback
/// repeats it), the song's mix everywhere else.
nonisolated struct MixPlan: Sendable {
    struct Region: Sendable {
        var start: Double
        var end: Double
        var mix: StemMix
    }

    var song: StemMix
    /// Loops with their own mix. Where they overlap, the first one counts.
    var regions: [Region]
    /// Instruments played on their own, everywhere in the song.
    var soloed: Set<String> = []

    func mix(at time: Double) -> StemMix {
        regions.first { time >= $0.start && time < $0.end }?.mix ?? song
    }

    /// The instrument's gain over the whole song: each point holds until the next one.
    func gainPoints(for stem: String, sampleRate: Double) -> [GainPoint] {
        let times = Set([0] + regions.flatMap { [$0.start, $0.end] }).sorted()
        var points: [GainPoint] = []
        for time in times {
            let mix = mix(at: time)
            let audible = !mix.muted.contains(stem) && (soloed.isEmpty || soloed.contains(stem))
            let gain = audible ? mix.volume(of: stem) : 0
            if points.last?.gain != gain {
                points.append(GainPoint(frame: Int64(time * sampleRate), gain: gain))
            }
        }
        return points
    }
}

/// From `frame` of the song on, the track plays with `gain`.
nonisolated struct GainPoint: Equatable, Sendable {
    var frame: Int64
    var gain: Float
}
