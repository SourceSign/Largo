import AVFoundation
import os

/// Audio unit behind each instrument's player that sets its level, following the position in the song:
/// a loop with its own mix starts and ends on the exact sample. (Changing `AVAudioPlayerNode.volume`
/// from a timer is too late to mute a drum hit on the first beat.)
nonisolated final class GainUnit: AUAudioUnit {
    /// Where in the song the player is: it plays `startFrame` at `startSample` on the mixer's clock.
    struct Timeline {
        /// Negative: not known, the next buffer is the start.
        var startSample: Int64 = -1
        var startFrame: Int64 = 0
        /// The loop being repeated (empty: none).
        var loopStart: Int64 = 0
        var loopEnd: Int64 = 0

        /// The song's frame `elapsed` samples after the start.
        func frame(after elapsed: Int64) -> Int64 {
            let frame = startFrame + elapsed
            guard loopEnd > loopStart, frame >= loopEnd else { return frame }
            return loopStart + (frame - loopEnd) % (loopEnd - loopStart)
        }
    }

    /// Marked as safe for the sandbox: without it, the sandboxed Mac app can't create the unit and crashes.
    private static let component = AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: 0x6C67_616E /* lgan */,
        componentManufacturer: 0x5372_6353 /* SrcS */,
        componentFlags: AudioComponentFlags.sandboxSafe.rawValue, componentFlagsMask: 0)
    private static let registered: Void = AUAudioUnit.registerSubclass(
        GainUnit.self, as: component, name: "SourceSign: Largo Gain", version: 1)

    /// A node for the audio engine, and the unit in it.
    static func makeNode() -> (node: AVAudioUnitEffect, unit: GainUnit)? {
        _ = registered
        let node = AVAudioUnitEffect(audioComponentDescription: component)
        return (node.auAudioUnit as? GainUnit).map { (node, $0) }
    }

    private let state = GainState()
    private var inputBus: AUAudioUnitBus!
    private var outputBus: AUAudioUnitBus!
    private var inputArray: AUAudioUnitBusArray!
    private var outputArray: AUAudioUnitBusArray!
    /// Holds the input when the host doesn't bring its own buffers.
    private var buffer: AVAudioPCMBuffer?

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        inputBus = try AUAudioUnitBus(format: format)
        outputBus = try AUAudioUnitBus(format: format)
        inputArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
        outputArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
        maximumFramesToRender = 4096
    }

    override var inputBusses: AUAudioUnitBusArray { inputArray }
    override var outputBusses: AUAudioUnitBusArray { outputArray }

    func setPoints(_ points: [GainPoint]) { state.setPoints(points) }
    func setTimeline(_ timeline: Timeline) { state.setTimeline(timeline) }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        buffer = AVAudioPCMBuffer(pcmFormat: outputBus.format, frameCapacity: maximumFramesToRender)
        state.ownBuffers = buffer?.mutableAudioBufferList
        state.setRampFrames(Int64(outputBus.format.sampleRate * 0.004))
    }

    override func deallocateRenderResources() {
        super.deallocateRenderResources()
        state.ownBuffers = nil
        buffer = nil
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        // No self in here: the audio thread must not wait for locks or allocate.
        let state = state
        return { flags, timestamp, frameCount, _, output, _, pullInput in
            guard let pullInput else { return kAudioUnitErr_NoConnection }
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            if buffers.first?.mData == nil {
                guard let ownBuffers = state.ownBuffers else { return kAudioUnitErr_Uninitialized }
                let own = UnsafeMutableAudioBufferListPointer(ownBuffers)
                for i in 0..<min(buffers.count, own.count) {
                    buffers[i].mData = own[i].mData
                    buffers[i].mDataByteSize = frameCount * 4
                }
            }
            let status = pullInput(flags, timestamp, frameCount, 0, output)
            guard status == noErr else { return status }
            state.apply(to: buffers, frames: Int(frameCount), at: Int64(timestamp.pointee.mSampleTime))
            return noErr
        }
    }
}

/// What the audio thread needs, in memory it can read without waiting: the app writes `pending`, and
/// the audio thread takes it over at its next buffer (or the one after, if the app is just writing).
nonisolated private final class GainState: @unchecked Sendable {
    private struct Values {
        var timeline = GainUnit.Timeline()
        var count = 0
        var rampFrames: Int64 = 176
    }
    /// Two per loop: enough for more loops than anyone draws; the rest of the song keeps the last gain.
    private static let capacity = 1024

    private let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
    private var pending = Values()
    private var isChanged = false
    private let pendingPoints = UnsafeMutablePointer<GainPoint>.allocate(capacity: capacity)

    /// The unit's own buffers; only changed while nothing is rendered.
    var ownBuffers: UnsafeMutablePointer<AudioBufferList>?

    // Only used on the audio thread.
    private var current = Values()
    private let points = UnsafeMutablePointer<GainPoint>.allocate(capacity: capacity)
    private var gain: Float = 1

    init() { lock.initialize(to: os_unfair_lock()) }

    deinit {
        lock.deallocate()
        pendingPoints.deallocate()
        points.deallocate()
    }

    func setPoints(_ new: [GainPoint]) {
        os_unfair_lock_lock(lock)
        pending.count = min(new.count, Self.capacity)
        for i in 0..<pending.count { pendingPoints[i] = new[i] }
        isChanged = true
        os_unfair_lock_unlock(lock)
    }

    func setTimeline(_ timeline: GainUnit.Timeline) {
        os_unfair_lock_lock(lock)
        pending.timeline = timeline
        isChanged = true
        os_unfair_lock_unlock(lock)
    }

    func setRampFrames(_ frames: Int64) {
        os_unfair_lock_lock(lock)
        pending.rampFrames = max(1, frames)
        isChanged = true
        os_unfair_lock_unlock(lock)
    }

    /// The audio thread: multiplies the buffers, which start at `sample` on the mixer's clock.
    func apply(to buffers: UnsafeMutableAudioBufferListPointer, frames: Int, at sample: Int64) {
        if os_unfair_lock_trylock(lock) {
            if isChanged {
                isChanged = false
                current = pending
                for i in 0..<current.count { points[i] = pendingPoints[i] }
                if current.timeline.startSample < 0 {
                    current.timeline.startSample = sample
                    pending.timeline.startSample = sample
                }
            }
            os_unfair_lock_unlock(lock)
        }
        let timeline = current.timeline
        let step = 1 / Float(current.rampFrames)
        var i = 0
        while i < frames {
            // Look ahead by the length of the fade, so it's over when the loop starts or ends: the
            // first beat is silent, or there in full.
            let untilStart = timeline.startSample - sample - Int64(i)
            let frame = timeline.frame(after: max(0, -untilStart) + current.rampFrames)
            var target: Float = 1
            var next = Int64.max
            for p in 0..<current.count {
                if points[p].frame <= frame { target = points[p].gain } else { next = points[p].frame; break }
            }
            if timeline.loopEnd > timeline.loopStart { next = min(next, max(timeline.loopEnd, frame + 1)) }
            // All samples up to the next change have the same target (before the start, nothing changes).
            let run = Int(min(Int64(frames - i), untilStart > 0 ? untilStart : next - frame))
            let start = gain
            for buffer in buffers {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                var g = start
                for k in i..<(i + run) {
                    if g < target { g = min(target, g + step) } else if g > target { g = max(target, g - step) }
                    data[k] *= g
                }
                gain = g
            }
            i += run
        }
    }
}
