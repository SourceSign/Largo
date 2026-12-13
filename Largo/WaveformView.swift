import SwiftUI
import LargoCore

/// Maps between song time and horizontal position for a window onto the song.
struct TimelineMapping {
    var start: Double
    var visible: Double
    var width: CGFloat

    /// A window of `visible` seconds with `time` in the center.
    static func centered(on time: Double, visible: Double, width: CGFloat) -> TimelineMapping {
        TimelineMapping(start: time - visible / 2, visible: visible, width: width)
    }

    var end: Double { start + visible }
    func x(_ time: Double) -> CGFloat { CGFloat((time - start) / visible) * width }
    func time(_ x: CGFloat) -> Double { start + Double(x / max(width, 1)) * visible }
}

/// Scrolling waveform and chord lane. The playhead stays centered and the song moves past it.
/// Tap to jump, pinch to zoom. A song can have several loops; only one is active, and touching
/// another one makes it the active one. Loop edges snap to the beats.
///
/// iPhone/iPad: dragging scrolls the song. Press and hold, then drag to draw a loop; hold inside a
/// loop for its menu; double-tap for a loop of the bar; drag the active loop's handles to resize
/// it; drag a loop's label to move the loop, tap it for the loop's menu (with Rename…).
/// Mac: dragging draws a loop (edges resize, inside moves), right-click for the menu.
struct ScrollingTimelineView: View {
    @ObservedObject var player: AudioPlayer
    @Environment(\.onArtwork) private var onArtwork
    @State private var pinchBase: Double?

    /// What the current drag on the waveform does; decided where the drag starts.
    private enum LoopDrag {
        case newLoop(anchor: Double)
        case resizeStart(fixedEnd: Double)
        case resizeEnd(fixedStart: Double)
        case move(start: Double, end: Double, grabbedAt: Double)
    }
    @State private var drag: LoopDrag?
    /// The loop as it's being dragged; written to the player when the drag ends.
    @State private var draftLoop: (start: Double, end: Double)?
    @State private var dragMoved = false
    @State private var dragStartX: CGFloat?
    /// The song time in the center while a loop is dragged past the edge of the view; nil: the playhead.
    @State private var scrolledCenter: Double?
    @State private var autoScrollTask: Task<Void, Never>?
    /// Where the pointer is during a drag, for scrolling on while it's held still past the edge.
    @State private var dragX: CGFloat = 0
    /// Goes back to false even when a drag is cancelled (then there's no onEnded).
    @GestureState private var isDragging = false
    /// Another loop that was touched: it becomes the active one once the touch drags or ends, not
    /// right away, so a long press on it can still open its menu.
    @State private var touchedLoop: LoopRegion?
    /// A loop picked for renaming or for its menu.
    private enum LoopTarget {
        case active, other(LoopRegion)
        /// The loop to pass to the player (nil: the active one).
        var region: LoopRegion? { if case .other(let loop) = self { loop } else { nil } }
    }
    @State private var renaming: LoopTarget?
    @State private var newName = ""
    #if os(iOS)
    /// The current touch scrolls the song (it moved before it was held long enough).
    @State private var isScrolling = false
    @State private var scrollStartTime = 0.0
    /// The current touch was held long enough to draw or move a loop.
    @State private var isHeld = false
    @State private var holdTask: Task<Void, Never>?
    @State private var holdCount = 0 // for the haptic tap when a hold starts
    /// The previous tap, for double taps. Its song time, since the first tap already recenters the song.
    @State private var lastTap: (date: Date, x: CGFloat, time: Double)?
    /// The loop whose menu is open (held inside it).
    @State private var menuLoop: LoopTarget?
    /// The active loop's edge being held: its handle is drawn bigger.
    @State private var grabbedEdge: Edge?
    @State private var grabCount = 0 // for the haptic tap when an edge is grabbed
    #endif

    /// How close (in points) to a loop edge counts as grabbing it.
    #if os(macOS)
    private let edgeTolerance: CGFloat = 6
    /// Dragging a loop this close to the view's edge scrolls the song (Mac: once the pointer leaves the view).
    private let autoScrollInset: CGFloat = 0
    /// How far into that zone the scrolling gets to its full speed.
    private let autoScrollRange: CGFloat = 150
    #else
    private let edgeTolerance: CGFloat = 16
    private let autoScrollInset: CGFloat = 28
    private let autoScrollRange: CGFloat = 40
    #endif
    private let minimumLoopLength = 0.1

    var body: some View {
        // Redraw every display frame while playing so scrolling is smooth.
        TimelineView(.animation(paused: !player.isPlaying)) { _ in
            GeometryReader { geo in
                let now = player.isPlaying ? player.currentPosition() : player.currentTime
                let map = TimelineMapping.centered(on: scrolledCenter ?? now, visible: player.visibleSeconds, width: geo.size.width)
                VStack(spacing: 4) {
                    waveform(map: map, now: now)
                        .frame(maxHeight: .infinity)
                    ChordLaneView(player: player, map: map, now: now)
                }
            }
        }
        .gesture(MagnifyGesture()
            .onChanged { g in
                if pinchBase == nil { pinchBase = player.visibleSeconds }
                let v = pinchBase! / g.magnification
                player.visibleSeconds = min(max(v, AudioPlayer.zoomRange.lowerBound), AudioPlayer.zoomRange.upperBound)
            }
            .onEnded { _ in pinchBase = nil })
        .alert("Rename Loop", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name, e.g. Chorus", text: $newName)
            Button("Save") {
                if let target = renaming { player.renameLoop(target.region, to: newName) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: {
            Text("Leave it empty for a number.")
        }
        #if os(iOS)
        .confirmationDialog(menuLoop.map(title(of:)) ?? "", isPresented: Binding(
            get: { menuLoop != nil }, set: { if !$0 { menuLoop = nil } }), titleVisibility: .visible) {
            switch menuLoop {
            case .active: loopMenu
            case .other(let loop): otherLoopMenu(loop)
            case nil: EmptyView()
            }
        }
        #endif
    }

    private func waveform(map: TimelineMapping, now: Double) -> some View {
        ZStack(alignment: .topLeading) {
            Canvas { ctx, size in
                // Loop regions behind, so they don't tint the waveform; outlines over it.
                for (a, b) in inactiveLoops.map({ ($0.start, $0.end) }) {
                    drawLoopRegion(a, b, strong: false, ctx: ctx, size: size, map: map)
                }
                if let (a, b) = displayedLoop { drawLoopRegion(a, b, strong: loopIsActive, ctx: ctx, size: size, map: map) }
                drawBeatGrid(ctx: ctx, size: size, map: map)
                drawWaveform(ctx: ctx, size: size, map: map, now: now)
                for loop in inactiveLoops {
                    drawLoopFrame(loop.start, loop.end, strong: false, ctx: ctx, size: size, map: map)
                }
                if let (a, b) = displayedLoop {
                    drawLoopFrame(a, b, strong: loopIsActive, grabbed: grabbedEdgeNow, ctx: ctx, size: size, map: map)
                }
                // Fixed playhead in the center
                let px = map.x(now)
                ctx.fill(Path(CGRect(x: px - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(.primary))
            }
            #if os(macOS)
            if draftLoop == nil {
                // Right-click on a loop for its menu.
                ForEach(player.otherLoops) { loop in
                    menuArea(loop.start, loop.end, map: map)
                        .contextMenu { otherLoopMenu(loop) } preview: { loopPreview(start: loop.start, end: loop.end) }
                        .accessibilityLabel(title(of: .other(loop)))
                        .accessibilityActions { otherLoopMenu(loop) }
                }
                if let a = player.loopStart, let b = player.loopEnd {
                    menuArea(a, b, map: map)
                        .contextMenu { loopMenu } preview: { loopPreview(start: a, end: b) }
                        .accessibilityLabel(title(of: .active))
                        .accessibilityActions { loopMenu }
                }
            }
            #endif
            ForEach(inactiveLoops) { loop in
                if map.x(loop.end) - map.x(loop.start) >= 64 { // only when the label fits
                    let target: LoopTarget = player.otherLoops.contains(loop) ? .other(loop) : .active
                    renameButton(loopLabel(title(of: target), strong: false, filled: false, hasMix: loop.mix != nil), target: target)
                    .position(x: (map.x(loop.start) + map.x(loop.end)) / 2, y: 18)
                }
            }
            if let (a, b) = displayedLoop, map.x(b) - map.x(a) >= 54 {
                renameButton(loopLabel(draftLoop == nil ? title(of: .active) : "Loop", strong: loopIsActive,
                                       filled: true, hasMix: showsActiveMix), target: .active)
                    .position(x: (map.x(a) + map.x(b)) / 2, y: 18)
            }
        }
        .contentShape(Rectangle())
        #if os(iOS)
        .gesture(touchGesture(map: map))
        .sensoryFeedback(.impact(weight: .medium), trigger: holdCount)
        .sensoryFeedback(.impact(weight: .light), trigger: grabCount)
        #else
        .gesture(mouseGesture(map: map))
        #endif
        .onChange(of: isDragging) { _, dragging in if !dragging { stopAutoScroll() } }
        .sensoryFeedback(.selection, trigger: draftLoop.map { $0.start * 1000 + $0.end } ?? 0)
        #if os(macOS)
        .onContinuousHover { phase in
            // Show a resize cursor over loop edges.
            if case .active(let point) = phase, isOnLoopEdge(point.x, map: map) {
                NSCursor.resizeLeftRight.set()
            } else {
                NSCursor.arrow.set()
            }
        }
        #endif
        .background(RoundedRectangle(cornerRadius: 8).fill(background))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
        .overlay {
            if player.fileURL != nil && player.waveform.isEmpty {
                ProgressView().controlSize(.small)
            }
        }
    }

    // MARK: Mouse (Mac)

    /// Drag draws a loop, on an edge it resizes it, inside it moves it; a click jumps.
    private func mouseGesture(map: TimelineMapping) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, dragging, _ in dragging = true }
            .onChanged { g in
                // A new drag. (A gesture can be cancelled without onEnded, so don't rely on the
                // previous one having been cleaned up.)
                if drag == nil || dragStartX != g.startLocation.x {
                    touchedLoop = nil
                    drag = beginDrag(at: g.startLocation.x, map: map)
                    dragStartX = g.startLocation.x
                    draftLoop = nil
                    dragMoved = false
                }
                guard dragMoved || abs(g.translation.width) > 3 else { return }
                dragMoved = true
                activateTouchedLoop()
                updateDraft(to: clamp(map.time(g.location.x)))
                autoScroll(at: g.location.x, map: map)
            }
            .onEnded { g in
                if dragMoved, let loop = draftLoop, loop.end - loop.start >= minimumLoopLength {
                    if case .newLoop = drag {
                        player.addLoop(start: loop.start, end: loop.end) // the previous loop stays
                        player.seek(to: loop.start)
                    } else {
                        player.setLoop(start: loop.start, end: loop.end)
                    }
                } else {
                    activateTouchedLoop()
                    player.seek(to: clamp(map.time(g.location.x))) // plain click
                }
                touchedLoop = nil
                drag = nil
                dragStartX = nil
                draftLoop = nil
                dragMoved = false
                stopAutoScroll()
            }
    }

    #if os(iOS)
    // MARK: Touch (iPhone, iPad)

    /// Dragging scrolls the song. Held still for a moment first, the drag draws a loop (inside a
    /// loop, the hold opens its menu). On the active loop's edges it resizes, on a loop's label it
    /// moves the loop, right away; a tap on the label opens the menu. A double tap makes a loop of the bar.
    private func touchGesture(map: TimelineMapping) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, dragging, _ in dragging = true }
            .onChanged { g in
                if dragStartX != g.startLocation.x { beginTouch(at: g.startLocation, map: map) }
                let distance = abs(g.translation.width)
                if drag != nil {
                    // Resizing or moving (right away), or drawing after a hold. Moving by the label
                    // needs a clear drag: a finger wobbles a little when it only taps the label.
                    let threshold: CGFloat = if case .move = drag { 10 } else { 3 }
                    guard dragMoved || distance > threshold else { return }
                    holdTask?.cancel()
                    dragMoved = true
                    activateTouchedLoop()
                    updateDraft(to: map.time(g.location.x))
                    autoScroll(at: g.location.x, map: map)
                } else if !isHeld && (isScrolling || distance > 6) {
                    if !isScrolling {
                        holdTask?.cancel()
                        isScrolling = true
                        scrollStartTime = player.currentTime
                        player.beginScrub()
                    }
                    // The song follows the finger: drag left to move forward.
                    player.scrub(to: scrollStartTime - Double(g.translation.width / max(map.width, 1)) * map.visible)
                }
            }
            .onEnded { g in
                holdTask?.cancel()
                if isScrolling {
                    player.endScrub()
                } else if case .move(let start, _, _) = drag, dragMoved, let loop = draftLoop,
                          abs(loop.start - start) < 0.001, let target = labelTarget(at: g.startLocation, map: map) {
                    // Dragged so little that the loop stayed on its beat: it was meant as a tap.
                    touchedLoop = nil
                    menuLoop = target
                } else if dragMoved, let loop = draftLoop, loop.end - loop.start >= minimumLoopLength {
                    if case .newLoop = drag {
                        player.addLoop(start: loop.start, end: loop.end) // the previous loop stays
                        player.seek(to: loop.start)
                    } else {
                        player.setLoop(start: loop.start, end: loop.end)
                    }
                } else if !isHeld && !dragMoved, let target = labelTarget(at: g.location, map: map) {
                    touchedLoop = nil // the menu is for that loop; don't make it the active one
                    menuLoop = target
                } else if !isHeld && !dragMoved {
                    tap(at: g.location.x, map: map)
                }
                touchedLoop = nil
                drag = nil
                dragStartX = nil
                draftLoop = nil
                dragMoved = false
                isScrolling = false
                isHeld = false
                grabbedEdge = nil
                stopAutoScroll()
            }
    }

    private func beginTouch(at point: CGPoint, map: TimelineMapping) {
        let x = point.x
        holdTask?.cancel()
        dragStartX = x
        draftLoop = nil
        dragMoved = false
        isScrolling = false
        isHeld = false
        touchedLoop = nil
        grabbedEdge = nil
        // The active loop's edges (with their handles) resize right away, and a loop's label moves
        // the loop (a tap on it renames it instead).
        drag = nil
        if let a = player.loopStart, let b = player.loopEnd {
            switch loopEdge(a, b, near: x, map: map) {
            case .start: drag = .resizeStart(fixedEnd: b)
            case .end: drag = .resizeEnd(fixedStart: a)
            case nil: break
            }
            if drag != nil {
                grabbedEdge = loopEdge(a, b, near: x, map: map)
                grabCount += 1
            }
        }
        if drag == nil, let target = labelTarget(at: point, map: map) {
            let t = clamp(map.time(x))
            switch target {
            case .active:
                if let a = player.loopStart, let b = player.loopEnd { drag = .move(start: a, end: b, grabbedAt: t) }
            case .other(let loop):
                touchedLoop = loop
                drag = .move(start: loop.start, end: loop.end, grabbedAt: t)
            }
            // Held on the label without dragging: the menu, like holding inside the loop.
            holdTask = Task {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, !dragMoved else { return }
                isHeld = true
                holdCount += 1
                touchedLoop = nil
                drag = nil
                menuLoop = target
            }
            return
        }
        guard drag == nil else { return }
        holdTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, !isScrolling else { return }
            isHeld = true
            holdCount += 1
            let t = clamp(map.time(x))
            if let loop = loop(at: t) {
                menuLoop = loop // held inside a loop: its menu, right away
            } else {
                // Elsewhere: a new loop. Show where it starts right away; dragging then extends it.
                let anchor = snapped(t)
                drag = .newLoop(anchor: anchor)
                draftLoop = (anchor, anchor)
            }
        }
    }

    /// The loop whose label is at `point` (the top row of a loop wide enough to show one).
    private func labelTarget(at point: CGPoint, map: TimelineMapping) -> LoopTarget? {
        guard point.y < 32 else { return nil }
        let t = map.time(point.x)
        if let a = player.loopStart, let b = player.loopEnd, t > a, t < b, map.x(b) - map.x(a) >= 54 {
            return .active
        }
        return player.otherLoops
            .first { t > $0.start && t < $0.end && map.x($0.end) - map.x($0.start) >= 64 }
            .map { .other($0) }
    }

    /// The loop at `t`, the active one first.
    private func loop(at t: Double) -> LoopTarget? {
        if let a = player.loopStart, let b = player.loopEnd, t > a, t < b { return .active }
        return player.otherLoops.first { t > $0.start && t < $0.end }.map { .other($0) }
    }

    /// One tap jumps there (into another loop: makes it the active one); two make a loop of the bar.
    private func tap(at x: CGFloat, map: TimelineMapping) {
        let t = clamp(map.time(x))
        if let last = lastTap, Date().timeIntervalSince(last.date) < 0.35, abs(last.x - x) < 30,
           let (a, b) = bar(at: last.time) {
            lastTap = nil
            player.addLoop(start: a, end: b)
            player.seek(to: a)
            return
        }
        lastTap = (Date(), x, t)
        if let loop = player.otherLoops.first(where: { t > $0.start && t < $0.end }) {
            player.activateLoop(loop)
        }
        player.seek(to: t)
    }
    #endif

    private func clamp(_ t: Double) -> Double { min(max(0, t), player.duration) }

    /// Translucent on the cover-art background (iPhone), so the colors show through.
    private var background: Color { onArtwork ? Color.black.opacity(0.2) : Color.waveformBackground }

    // MARK: Loop editing

    private enum Edge { case start, end }

    /// The edge of the loop a...b under `x`, if any (the closer one when the loop is very narrow).
    private func loopEdge(_ a: Double, _ b: Double, near x: CGFloat, map: TimelineMapping) -> Edge? {
        let da = abs(x - map.x(a)), db = abs(x - map.x(b))
        guard min(da, db) <= edgeTolerance else { return nil }
        return da <= db ? .start : .end
    }

    /// Whether `x` is on any loop's edge (for the Mac's resize cursor).
    private func isOnLoopEdge(_ x: CGFloat, map: TimelineMapping) -> Bool {
        var loops = player.otherLoops.map { ($0.start, $0.end) }
        if let a = player.loopStart, let b = player.loopEnd { loops.append((a, b)) }
        return loops.contains { loopEdge($0.0, $0.1, near: x, map: map) != nil }
    }

    /// The active loop takes the touch first; touching another loop makes it the active one.
    private func beginDrag(at x: CGFloat, map: TimelineMapping) -> LoopDrag {
        let t = clamp(map.time(x))
        if let a = player.loopStart, let b = player.loopEnd, let drag = loopDrag(a, b, x: x, t: t, map: map) {
            return drag
        }
        for loop in player.otherLoops {
            if let drag = loopDrag(loop.start, loop.end, x: x, t: t, map: map) {
                touchedLoop = loop
                return drag
            }
        }
        return .newLoop(anchor: snapped(t))
    }

    /// How far `x` is past the edge where the song starts to scroll (negative: on the left). Only
    /// when the drag went that way, so one that starts near the edge doesn't scroll by itself.
    private func autoScrollDepth(at x: CGFloat, width: CGFloat) -> CGFloat {
        let startX = dragStartX ?? x
        if x > startX { return max(0, x - (width - autoScrollInset)) }
        if x < startX { return min(0, x - autoScrollInset) }
        return 0
    }

    /// A loop dragged past the edge of the view: the song scrolls on that way, faster the further
    /// out the pointer is and the longer the loop gets, so a loop can be longer than what's visible.
    /// Playback isn't affected.
    private func autoScroll(at x: CGFloat, map: TimelineMapping) {
        dragX = x
        guard autoScrollTask == nil, autoScrollDepth(at: x, width: map.width) != 0 else { return }
        // From here on the view stays where the drag takes it, instead of following the playhead.
        if scrolledCenter == nil { scrolledCenter = map.start + map.visible / 2 }
        autoScrollTask = Task {
            var last = Date()
            while !Task.isCancelled, drag != nil, let center = scrolledCenter {
                let depth = autoScrollDepth(at: dragX, width: map.width)
                guard depth != 0 else { break }
                let elapsed = min(Date().timeIntervalSince(last), 0.1)
                last = Date()
                let visible = player.visibleSeconds
                let speed = visible * (0.25 + 1.75 * Double(min(abs(depth) / autoScrollRange, 1)))
                    * autoScrollBoost(visible: visible) // song seconds per second
                // Stop shortly after the song's end (or before its start) is in view.
                let new = depth > 0
                    ? min(center + speed * elapsed, max(center, player.duration - visible * 0.4))
                    : max(center - speed * elapsed, min(center, visible * 0.4))
                scrolledCenter = new
                updateDraft(to: clamp(TimelineMapping.centered(on: new, visible: visible, width: map.width).time(dragX)))
                try? await Task.sleep(for: .milliseconds(16))
            }
            if !Task.isCancelled { autoScrollTask = nil }
        }
    }

    /// Speeds up the scrolling as the loop outgrows the view: 1 while it fits, 2 at four times the
    /// visible length, 3 at nine times. The square root keeps long loops controllable. Moving a
    /// loop doesn't change its length, so that isn't sped up.
    private func autoScrollBoost(visible: Double) -> Double {
        if case .move = drag { return 1 }
        guard let loop = draftLoop, visible > 0 else { return 1 }
        return max(1, (loop.end - loop.start) / visible).squareRoot()
    }

    /// The drag is over: back to the playhead.
    private func stopAutoScroll() {
        autoScrollTask?.cancel()
        autoScrollTask = nil
        scrolledCenter = nil
    }

    private func activateTouchedLoop() {
        if let loop = touchedLoop { player.activateLoop(loop) }
        touchedLoop = nil
    }

    /// Resizing or moving the loop a...b, if the touch at `x` is on it.
    private func loopDrag(_ a: Double, _ b: Double, x: CGFloat, t: Double, map: TimelineMapping) -> LoopDrag? {
        switch loopEdge(a, b, near: x, map: map) {
        case .start: return .resizeStart(fixedEnd: b)
        case .end: return .resizeEnd(fixedStart: a)
        case nil: return t > a && t < b ? .move(start: a, end: b, grabbedAt: t) : nil
        }
    }

    /// Edges snap to the nearest beat, so loops start and end in time.
    private func updateDraft(to t: Double) {
        switch drag {
        case .newLoop(let anchor):
            let edge = snapped(t)
            draftLoop = (min(anchor, edge), max(anchor, edge))
        case .resizeStart(let end):
            draftLoop = (min(snapped(t), end - minimumLoopLength), end)
        case .resizeEnd(let start):
            draftLoop = (start, max(snapped(t), start + minimumLoopLength))
        case .move(let start, let end, let grabbedAt):
            let length = end - start
            let newStart = min(max(0, snapped(start + t - grabbedAt)), player.duration - length)
            draftLoop = (newStart, newStart + length)
        case nil:
            break
        }
    }

    /// The beat nearest to `t`; `t` itself while there's no beat grid yet.
    private func snapped(_ t: Double) -> Double {
        let t = clamp(t)
        guard let grid = player.beatGrid, !grid.beats.isEmpty else { return t }
        let i = grid.beatIndex(at: t) ?? 0
        let next = min(i + 1, grid.beats.count - 1)
        return clamp(abs(grid.beats[i] - t) <= abs(grid.beats[next] - t) ? grid.beats[i] : grid.beats[next])
    }

    /// Start and end of the bar around `t`, or nil without a beat grid.
    private func bar(at t: Double) -> (Double, Double)? {
        guard let grid = player.beatGrid, var first = grid.beatIndex(at: t) else { return nil }
        while first > 0 && !grid.isDownbeat(first) { first -= 1 }
        let next = first + grid.beatsPerBar
        return (grid.beats[first], next < grid.beats.count ? grid.beats[next] : player.duration)
    }

    private func drawWaveform(ctx: GraphicsContext, size: CGSize, map: TimelineMapping, now: Double) {
        guard !player.waveform.isEmpty, player.duration > 0 else { return }
        let shape = WaveformShape.path(peaks: player.waveform, duration: player.duration, map: map,
                                       height: size.height, inset: 4)
        // One shape, filled twice: light gray left of the playhead, the play button's color to the right.
        // Opaque base first so grid lines don't show through the translucent grays.
        if !onArtwork { ctx.fill(shape, with: .color(Color.waveformBackground)) }
        let playheadX = map.x(now)
        var played = ctx
        played.clip(to: Path(CGRect(x: 0, y: 0, width: max(0, playheadX), height: size.height)))
        played.fill(shape, with: .color(.secondary.opacity(0.3)))
        var unplayed = ctx
        unplayed.clip(to: Path(CGRect(x: playheadX, y: 0, width: max(0, size.width - playheadX), height: size.height)))
        unplayed.fill(shape, with: .color(.transport))
    }

    /// Faint beat lines, stronger bar lines, and bar numbers along the bottom.
    private func drawBeatGrid(ctx: GraphicsContext, size: CGSize, map: TimelineMapping) {
        guard let grid = player.beatGrid, let first = grid.beatIndex(at: map.start) ?? (grid.beats.isEmpty ? nil : 0)
        else { return }
        let beatWidth = map.x(60 / grid.bpm) - map.x(0)
        let barWidth = beatWidth * CGFloat(grid.beatsPerBar)
        // When zoomed out, label only every 2nd/4th/8th... bar so numbers don't overlap.
        var labelEvery = 1
        while barWidth * CGFloat(labelEvery) < 28 { labelEvery *= 2 }

        var beatLines = Path(), barLines = Path()
        var i = first
        while i < grid.beats.count, grid.beats[i] <= map.end {
            let x = map.x(grid.beats[i])
            if grid.isDownbeat(i) {
                barLines.addRect(CGRect(x: x - 0.5, y: 0, width: 1, height: size.height))
                let bar = grid.position(ofBeat: i).bar
                if (bar - 1) % labelEvery == 0 {
                    let text = ctx.resolve(Text("\(bar)").font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary))
                    ctx.draw(text, at: CGPoint(x: x + 3, y: size.height - 3), anchor: .bottomLeading)
                }
            } else if beatWidth >= 6 {
                beatLines.addRect(CGRect(x: x - 0.25, y: 0, width: 0.5, height: size.height))
            }
            i += 1
        }
        ctx.fill(beatLines, with: .color(.secondary.opacity(0.18)))
        ctx.fill(barLines, with: .color(.secondary.opacity(0.5)))
    }

    /// The loop being dragged, or else the saved loop.
    private var displayedLoop: (Double, Double)? {
        if let draft = draftLoop { return (draft.start, draft.end) }
        if let a = player.loopStart, let b = player.loopEnd { return (a, b) }
        return nil
    }

    /// The other loops, plus the active one while a new loop is being drawn (it stays).
    private var inactiveLoops: [LoopRegion] {
        var loops = player.otherLoops
        if case .newLoop = drag, draftLoop != nil, let a = player.loopStart, let b = player.loopEnd {
            loops.append(LoopRegion(start: a, end: b, name: player.loopName, mix: player.loopMix))
        }
        return loops
    }

    /// The handle drawn bigger (iPhone/iPad only; the Mac shows a resize cursor instead).
    private var grabbedEdgeNow: Edge? {
        #if os(iOS)
        grabbedEdge
        #else
        nil
        #endif
    }

    /// The active loop has its own mix (a new loop being drawn doesn't).
    private var showsActiveMix: Bool {
        if case .newLoop = drag { return false }
        return player.loopMix != nil
    }

    /// Strong while looping or being edited, faint when the loop is switched off.
    private var loopIsActive: Bool { player.loopEnabled || draftLoop != nil }

    private func title(of target: LoopTarget) -> String { player.loopTitle(target.region) }

    private func startRenaming(_ target: LoopTarget) {
        newName = target.region?.name ?? (target.region == nil ? player.loopName ?? "" : "")
        #if os(iOS)
        // Chosen from the loop's menu: let the menu close before the rename dialog opens.
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            renaming = target
        }
        #else
        renaming = target
        #endif
    }

    private func drawLoopRegion(_ a: Double, _ b: Double, strong: Bool, ctx: GraphicsContext, size: CGSize,
                                map: TimelineMapping) {
        ctx.fill(Path(CGRect(x: map.x(a), y: 0, width: max(1, map.x(b) - map.x(a)), height: size.height)),
                 with: .color(.brand.opacity(strong ? 0.16 : 0.06)))
    }

    private func drawLoopFrame(_ a: Double, _ b: Double, strong: Bool, grabbed: Edge? = nil,
                               ctx: GraphicsContext, size: CGSize, map: TimelineMapping) {
        let rect = CGRect(x: map.x(a), y: 0, width: max(1, map.x(b) - map.x(a)), height: size.height)
        ctx.stroke(Path(rect.insetBy(dx: 0.5, dy: 0.5)),
                   with: .color(.brand.opacity(strong ? 0.8 : 0.35)), lineWidth: 1)
        #if os(iOS)
        // Handles on the active loop's edges: drag them to resize (elsewhere, dragging scrolls).
        // The grabbed one is bigger, so it's clear what the finger holds.
        if strong {
            for (x, edge) in [(rect.minX, Edge.start), (rect.maxX, Edge.end)] {
                let (w, h): (CGFloat, CGFloat) = edge == grabbed ? (10, 60) : (6, 36)
                ctx.fill(Path(roundedRect: CGRect(x: x - w / 2, y: size.height / 2 - h / 2, width: w, height: h),
                              cornerRadius: w / 2), with: .color(.brand))
            }
        }
        #endif
    }

    /// Label at the top of a loop: filled for the active loop, outlined for the others.
    /// A loop with its own mix also shows the mixer's symbol.
    private func loopLabel(_ text: String, strong: Bool, filled: Bool, hasMix: Bool) -> some View {
        HStack(spacing: 4) {
            Text(text)
            if hasMix { Image(systemName: "slider.vertical.3").imageScale(.small).accessibilityLabel("Own mix") }
        }
            .font(.caption.weight(.semibold))
            .foregroundStyle(filled ? Color.white : Color.brand.opacity(0.8))
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background {
                if filled {
                    Capsule().fill(Color.brand.opacity(strong ? 1 : 0.45))
                } else {
                    Capsule().strokeBorder(Color.brand.opacity(0.5), lineWidth: 1)
                        .background(Capsule().fill(background.opacity(0.8)))
                }
            }
            .allowsHitTesting(false)
    }

    /// iPhone/iPad: tapping a loop's label opens its menu (the waveform's touch gesture handles the
    /// tap, see `labelTarget`, since a button there wouldn't get it). Mac: right-click the loop.
    @ViewBuilder
    private func renameButton<Label: View>(_ label: Label, target: LoopTarget) -> some View {
        #if os(iOS)
        label
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Opens the loop's menu")
            .accessibilityAction { menuLoop = target }
        #else
        label
        #endif
    }

    /// Where a right-click on the loop a...b opens its menu.
    private func menuArea(_ a: Double, _ b: Double, map: TimelineMapping) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .frame(width: max(1, map.x(b) - map.x(a)))
            .frame(maxHeight: .infinity)
            .offset(x: map.x(a))
            .accessibilityElement()
    }

    /// Menu for a long press (right-click on the Mac) on the active loop.
    @ViewBuilder
    private var loopMenu: some View {
        Button(player.loopEnabled ? "Turn Loop Off" : "Turn Loop On",
               systemImage: player.loopEnabled ? "repeat.circle" : "repeat") {
            player.loopEnabled.toggle()
        }
        Button("Rename…", systemImage: "pencil") { startRenaming(.active) }
        Button("Delete Loop", systemImage: "trash", role: .destructive) {
            player.clearLoop()
        }
    }

    /// Menu for a long press on one of the other loops.
    @ViewBuilder
    private func otherLoopMenu(_ loop: LoopRegion) -> some View {
        Button("Use This Loop", systemImage: "repeat") {
            player.activateLoop(loop)
            player.seek(to: loop.start)
        }
        Button("Rename…", systemImage: "pencil") { startRenaming(.other(loop)) }
        Button("Delete Loop", systemImage: "trash", role: .destructive) {
            player.deleteLoop(loop)
        }
    }

    /// Shown above the menu on iPhone/iPad while long-pressing.
    private func loopPreview(start: Double, end: Double) -> some View {
        Text("Loop  \(clock(start)) – \(clock(end))")
            .font(.headline)
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.brand)
    }
}

/// Thin full-song waveform with the visible window outlined. Click or drag to jump.
struct OverviewView: View {
    @ObservedObject var player: AudioPlayer

    var body: some View {
        GeometryReader { geo in
            let full = TimelineMapping(start: 0, visible: max(player.duration, 0.001), width: geo.size.width)
            Canvas { ctx, size in
                if !player.waveform.isEmpty {
                    let shape = WaveformShape.path(peaks: player.waveform, duration: player.duration, map: full,
                                                   height: size.height, inset: 1)
                    ctx.fill(shape, with: .color(.secondary.opacity(0.5)))
                }
                if let a = player.loopStart, let b = player.loopEnd {
                    ctx.fill(Path(CGRect(x: full.x(a), y: 0, width: max(1, full.x(b) - full.x(a)), height: size.height)),
                             with: .color(.brand.opacity(player.loopEnabled ? 0.25 : 0.1)))
                }
                // Visible window
                let half = player.visibleSeconds / 2
                let wx0 = full.x(player.currentTime - half), wx1 = full.x(player.currentTime + half)
                ctx.stroke(Path(roundedRect: CGRect(x: wx0, y: 0.5, width: wx1 - wx0, height: size.height - 1), cornerRadius: 3),
                           with: .color(.brand), lineWidth: 1)
                ctx.fill(Path(CGRect(x: full.x(player.currentTime) - 0.5, y: 0, width: 1, height: size.height)),
                         with: .color(.primary))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                player.seek(to: min(max(0, full.time(g.location.x)), player.duration))
            })
        }
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.06)))
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}

/// Builds a smooth, mirrored waveform outline.
enum WaveformShape {
    /// Pixels between outline points; curves fill in between.
    static let step: CGFloat = 1

    /// `peaks` cover the whole song evenly. Samples are taken on a grid fixed to song time
    /// (not to the screen), so the shape doesn't shimmer while it scrolls.
    static func path(peaks: [Float], duration: Double, map: TimelineMapping,
                     height: CGFloat, inset: CGFloat) -> Path {
        let perSecond = Double(peaks.count) / duration
        let secondsPerSample = map.visible / Double(max(map.width, 1)) * Double(step)
        let first = max(0, Int(floor(map.start / secondsPerSample)) - 3)
        let last = min(Int(ceil(duration / secondsPerSample)),
                       Int(ceil(map.end / secondsPerSample)) + 3)
        guard first < last else { return Path() }

        var xs: [CGFloat] = []
        var amps: [CGFloat] = []
        for k in first...last {
            let t0 = Double(k) * secondsPerSample
            let lo = min(peaks.count - 1, Int(t0 * perSecond))
            let hi = min(peaks.count, max(lo + 1, Int((t0 + secondsPerSample) * perSecond)))
            var p: Float = 0
            for i in lo..<hi { p = max(p, peaks[i]) }
            xs.append(map.x(min(t0, duration)))
            amps.append(CGFloat(p))
        }
        amps = smoothed(amps)
        amps[0] = 0                      // close the shape at the song start
        if last == Int(ceil(duration / secondsPerSample)) { amps[amps.count - 1] = 0 } // and end

        let mid = height / 2
        let scale = height / 2 - inset
        let top = zip(xs, amps).map { CGPoint(x: $0, y: mid - max(0.5, $1 * scale)) }
        let bottom = zip(xs, amps).map { CGPoint(x: $0, y: mid + max(0.5, $1 * scale)) }.reversed()

        var path = Path()
        path.move(to: top[0])
        addCurve(through: top, to: &path)
        path.addLine(to: bottom.first!)
        addCurve(through: Array(bottom), to: &path)
        path.closeSubpath()
        return path
    }

    /// Quadratic curves through the midpoints between samples, which gives a smooth line
    /// that never overshoots the sample values.
    private static func addCurve(through points: [CGPoint], to path: inout Path) {
        guard points.count > 1 else { return }
        for i in 1..<points.count {
            let mid = CGPoint(x: (points[i - 1].x + points[i].x) / 2, y: (points[i - 1].y + points[i].y) / 2)
            path.addQuadCurve(to: mid, control: points[i - 1])
        }
        path.addLine(to: points[points.count - 1])
    }

    /// Light [1 2 3 2 1] blur that softens spikes but keeps the beat shape.
    private static func smoothed(_ v: [CGFloat]) -> [CGFloat] {
        let kernel: [CGFloat] = [1, 2, 3, 2, 1]
        return v.indices.map { i in
            var sum: CGFloat = 0, weight: CGFloat = 0
            for (j, k) in kernel.enumerated() {
                let idx = i + j - 2
                if idx >= 0 && idx < v.count { sum += v[idx] * k; weight += k }
            }
            // Blend with the raw peak so loud hits stay visible.
            return max(sum / weight, v[i] * 1)
        }
    }
}
