# Largo

Practice player for learning songs by ear (in the spirit of Capo): slow down without changing
pitch, transpose, loop sections, and follow detected chords, key, tempo and bars on a scrolling
waveform. One SwiftUI app for iPhone, iPad and Mac (bundle ID `de.sourcesign.Largo`).
Version 1.0 was submitted to the App Store; 1.1 (instrument separation, mixer, multiple loops) is being prepared.

## Layout

- `Largo.xcodeproj` – one **multiplatform** app target (iOS/iPadOS 17+, macOS 14+). The `Largo/`
  folder is a file-system-synchronized group: every file in it is part of the target
  automatically (no project-file edits needed). Files that must *not* be bundled live outside it
  (`Largo-iOS-Info.plist`, `Largo-macOS.entitlements`).
- `Largo/` – app code:
  - `AudioPlayer.swift` – `@MainActor ObservableObject`: AVAudioEngine playback
    (player node → `AVAudioUnitTimePitch` → mixer), loop scheduling, iOS audio session,
    song identification, settings/cache loading. The single source of truth for UI state.
  - `CompactPlayerView.swift` – iPhone layout (Podcasts "Now Playing" style).
  - `WidePlayerView.swift` – Mac and iPad layout: waveform on top, rounded `CommandBar` at the bottom.
  - `WaveformView.swift` – scrolling waveform (`ScrollingTimelineView`), loop editing, overview.
  - `StemSeparator.swift` – splits a song into instruments with the Demucs model (Core ML) on the
    device; STFT/inverse STFT in vDSP, stems written as AAC.
  - `StemMix.swift` (a mix, and `MixPlan`: which mix applies where in the song), `GainUnit.swift`
    (audio unit behind each stem's player that applies it).
  - `Playalong.swift` (renders the song or a loop offline to AAC), `ExportView.swift` (its sheet).
  - `ChordLaneView.swift`, `PlaybackPopovers.swift` (1× and key buttons + popovers, `TickRuler`,
    `CoverArt`), `MixerView.swift` (mixer button and mixing desk: faders, live meters, mute/solo), `MusicSlider.swift`, `SongLibrary.swift`, `ContentView.swift` (picks the layout),
    `LargoApp.swift` (scenes, menu commands/shortcuts), `Previews.swift` (sample data, DEBUG only).
- `LargoCore/` – local Swift package (no UI): `WaveformAnalyzer`, `ChordAnalyzer`,
  `BeatAnalyzer`, `SongAnalyzer`, model types (`Chord`, `ChordAnalysis`, `BeatGrid`, … – Codable).
- `Design/` – scripts that generate assets: `make-app-icon.swift` (all icon sizes),
  `make-demo-song.sh` (+ `.py`, `tag-audio.swift`) for `Largo/LargoDemo.m4a`.
- `Experiments/StemSeparation/` – Python scripts that convert Demucs to Core ML
  (`convert.py htdemucs_6s` → copy to `Largo/Demucs.mlpackage`) and the feasibility test results.
- `AppStore/` – store text, privacy policy (also published at https://sourcesign.de/largo/privacy/
  via the Hugo site in `~/Documents/Work/hugo/hugo4SourceSign`), review notes, screenshots.

## Build and test

```bash
# App (unsigned builds are fine for checking compilation)
xcodebuild -project Largo.xcodeproj -scheme Largo -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Largo.xcodeproj -scheme Largo -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build

# Analysis tests (~20 s)
cd LargoCore && swift test
```

- Always build **both** macOS and iOS after changes – much code is behind `#if os(...)`.
  Also check a Release build occasionally (`-configuration Release`): previews and `PreviewData`
  exist only in DEBUG, so a `#Preview` outside `#if DEBUG` breaks Release.
- Debug builds accept `-open /path/to/song` as a launch argument to open a file at launch
  (useful with `xcrun simctl launch … -open <path>`). On first launch with an empty library the
  built-in demo song opens.
- For English UI in the simulator: `xcrun simctl launch <device> de.sourcesign.Largo -AppleLanguages "(en)" -AppleLocale en_US`.
- `ImageRenderer` snapshots can't draw native AppKit/UIKit controls (sliders, menus, pickers):
  they appear as yellow/red placeholders. Use the simulator for real screenshots.

## Conventions

- Swift 5 language mode with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, approachable concurrency
  and `MemberImportVisibility`: every app file that uses LargoCore types needs `import LargoCore`.
  Background work uses `Task.detached` and hops back with `MainActor.run`.
- Platform differences via `#if os(iOS)` / `#if os(macOS)`; layout differences via
  `horizontalSizeClass` (compact = iPhone layout, also in narrow iPad split view).
- Colors: `Color.brand` (the red `AccentColor` asset – use it instead of `Color.accentColor`, which
  the Mac replaces with the system accent), `Color.transport` (play button and unplayed
  waveform), `Color.waveformBackground`.
- Popovers use `.presentationCompactAdaptation(.popover)` so they stay bubbles on iPhone; on iOS
  they page with a `TabView`, on the Mac both parts are stacked (`TwoPartPopover`). Buttons inside
  popovers need explicit `foregroundStyle(Color.brand)` – tint isn't inherited.
- Keep comments short and explain *why*. Match the existing code style.

## Behavior worth knowing

- **Audio graph:** `AVAudioUnitTimePitch` can't convert formats, so on load both of its
  connections are re-made with the file's processing format; the mixer converts to the device.
- **Loops / waveform gestures** (`WaveformView.swift`): iOS (`touchGesture`) – drag scrolls
  (`beginScrub`/`scrub`/`endScrub`, also used by ⏪/⏩), hold 0.4 s then drag draws a loop (its start
  shows when the hold is recognized), holding inside a loop opens its menu right away, double-tap
  makes a loop of the bar, the active loop's edge handles resize (the grabbed handle grows), dragging
  a label moves the loop and tapping it opens the menu (handled by the gesture itself: a Button there
  doesn't get the tap). Rename… waits for the menu to close before the alert opens. Mac (`mouseGesture`) – drag draws, edges resize, inside
  moves, right-click menu with Rename…. Names: `loopName` (active) and `LoopRegion.name`.
  Edges snap to beats (`snapped`). `loopStart`/`loopEnd`/`loopEnabled` are the *active* loop
  (playback, shortcuts); `otherLoops` holds the rest (`activateLoop` swaps one in).
  The player's loop only updates when a drag ends: `setLoop` reschedules audio.
  Dragging a loop past the view's edge scrolls on (`autoScroll`): `scrolledCenter` then replaces the
  playhead as the view's center until the drag ends; playback isn't affected.
  The speed grows with the pointer's distance and with the loop's length (`autoScrollBoost`).
- **Song library** (`SongLibrary.swift`): a song's ID is a SHA-256 fingerprint of
  title + artist + duration (rounded to the second) – deliberately simple (KISS); unknown songs
  just start fresh. Settings JSON in Application Support/Songs. **Songs aren't copied:** a bookmark
  to the original (security-scoped on the Mac, entitlement in `Largo-macOS.entitlements`). Exceptions:
  files dropped onto Largo on iPad (iOS lends a temporary copy) are copied into the library, the demo
  is stored by name (`bundledFile`, the app's path changes with updates). Copies from Largo 1.0 are
  deleted once the song is reopened from its original. Saved automatically (throttled), on pause, on song switch,
  backgrounding (iOS) and quit (Mac).
- **Analysis cache:** waveform + `SongAnalysis` in Caches/Songs. When chord/beat detection or
  waveform output changes, **bump `SongLibrary.analysisVersion`** so old results are recomputed;
  `cleanUpCaches()` deletes outdated versions at launch, and all caches (waveform, analysis,
  stems) of songs outside the 10 recent ones (`maxSongsWithCaches`).
- **Stems:** when a song is opened, its stems (vocals, guitar, piano – shown as "Keys" –, bass,
  drums, other) come from Caches/Songs/<id>.stems-v1 or are separated in the background
  (~40 s per song on an iPhone, ~18 s on an M2). One `AVAudioPlayerNode` per stem, all mixed
  before time-pitch. They must start on the same sample of the *mixer's* clock
  (`startPlayers`): `play(at:)` with a host time drifts apart once time-pitch changes the speed.
  The Neural Engine gives wrong results, so the model runs on `.cpuAndGPU`; iOS doesn't allow GPU
  work in the background, so an interrupted separation restarts when the app becomes active.
  Bump `SongLibrary.stemsVersion` when the model changes.
- **Mixes per loop:** `songMix` applies everywhere, except inside loops with their own mix (`loopMix`
  for the active loop, `LoopRegion.mix` for the others; nil = the song's) – also when the loop isn't
  repeated. Overlaps: the active loop first, then the shortest. `mixScope` is what the mixer edits.
  Levels are set by `GainUnit` on the exact sample (4 ms fades that end at the loop's edge), not by
  `AVAudioPlayerNode.volume`: from a timer that's too late for a drum hit on the first beat.
  `schedule` has to pass every new schedule on to it (`setTimeline`).
  Demucs is MIT-licensed: its license text must be shown in the app.
- **Playalong export:** `AudioPlayer.playalong(of:repeats:)` describes what to export,
  `PlayalongExporter` renders it with the same units as playback, in an offline engine. Changes to the
  audio graph have to be made in both. Time-pitch is late at its output without reporting a latency:
  `timePitchDelay` is measured (for `overlap` 8) and cut off. M4A because Apple has no MP3 encoder.
- **Detection quality:** works well on the demo; on real recordings, sustained notes and the 7th
  overtone can produce false seventh chords. A global `seventhWeight` change loses real 7ths
  (tests fail) – tune on real songs before changing the analyzer.

## App Store

- Privacy: no data collected; `Largo/PrivacyInfo.xcprivacy` declares only UserDefaults (CA92.1).
  Adding analytics, networking or new "required reason" APIs means updating the manifest,
  the App Privacy answers and `AppStore/privacy-policy.md`.
- `ITSAppUsesNonExemptEncryption = NO` (hashing only), Mac category Music, background audio on iOS.
- Each upload needs a higher build number (`CURRENT_PROJECT_VERSION`).
- Apple Music tracks are DRM-protected and can't be analyzed – don't promise that.

## Working with the owner

- Lars writes in English or German; answer in the language he uses.
- Prefers simple solutions (KISS) and Apple-like UI (Podcasts / Music as references).
- Don't commit or push unless asked. `main` tracks `origin` (github.com/SourceSign/Largo).

## Ideas for later

Song list with delete on
iPhone, import from the Music library (non-DRM files), German localization, loop snapping to
beats, dark-mode contrast of the played waveform inside a loop, the key button showing "♮"
while the analysis is still running.
