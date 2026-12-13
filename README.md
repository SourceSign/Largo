# Largo

An app for iPhone, iPad and Mac for learning songs by ear. Open a song, and Largo shows its
waveform, chords, key, tempo and bars – then lets you slow it down, change its key and loop any
part until you've got it. Everything runs on the device; Largo collects no data.

## Features

- **Speed** 0.25×–2× with the pitch kept the same (`AVAudioUnitTimePitch`). The 1× button opens a
  popover with practice presets (0.5–1×) and a tick ruler for any speed.
- **Key**: transpose ±12 semitones and fine-tune ±50 cents. The key button opens a popover with
  − / + and a cents ruler. Chords, key and tempo display follow the settings.
- **Scrolling waveform**: the playhead stays in the center and the song moves past it, with bar
  lines, bar numbers and a chord lane underneath. Tap to jump, tap a chord to jump to it, pinch or
  ⌘+/⌘− to zoom. On iPhone and iPad, drag to scroll through the song.
- **Loops**, like regions in Capo. Edges snap to the beats.
  - iPhone/iPad: press and hold, then drag to draw a loop (its start appears when the hold is
    recognized); double-tap for a loop of that bar; drag the handles on the active loop's edges to
    resize it; drag its label to move it. Tap the label or long-press the loop for *Turn Loop Off*,
    *Use This Loop*, *Rename…* (e.g. "Chorus", "Solo") and *Delete Loop*.
  - Mac: drag to draw a loop, drag its edges to resize it, inside it to move it; right-click for
    the menu (including *Rename…*).
  - Loops can be longer than what's visible: drag past the edge of the waveform and the song scrolls on.
  - A song can have several loops; one is active, and tapping another makes it the active one.
    Playback repeats the active loop without gaps.
  - Each loop can have its own mix (pick it at the top of the mixer), e.g. without drums and guitar.
    It applies whenever playback is inside the loop, also with looping turned off.
- **Chord, key, tempo and bar detection** (see below). Chords snap to beats. On Mac and iPad the
  "…" menu switches between 3/4 and 4/4 and moves the bar lines if the downbeat was guessed wrong.
- **Export playalongs**: saves the song, or a loop repeated as often as you like, as an M4A file with
  the current speed, key and mixes, to play in any other app.
- **Remembers every song**: speed, key, loop, bars, position and zoom are restored when a song is
  opened again; the last song reopens at launch. Waveform, analysis and instrument tracks are
  cached for the 10 most recent songs (older ones are computed again when opened).
- **Demo song** built in; it opens on first launch.
- Cover art from the file's tags, background playback and AirPlay on iOS, light and dark mode.

### Layouts

- **iPhone** – in the style of the Podcasts "Now Playing" screen (in landscape like Apple Music: waveform on the left, controls on the right): the waveform as a square
  "cover", title with key and tempo, a time slider marking the loops, one row of controls
  (1× · ⏪ · play · ⏩ · key; tap ⏪/⏩ to jump to the start/end, hold to rewind/fast forward) and the
  system volume slider, on a background of the blurred cover art.
- **iPad and Mac** – in the style of Podcasts on the Mac: the waveform fills the window, with a
  rounded command bar at the bottom (transport, cover/title/progress, "…" menu, AirPlay, volume).
  In a narrow iPad split view, the iPhone layout is used.

### Keyboard shortcuts (Mac, iPad with keyboard)

| Key | Action |
|---|---|
| Space | Play / pause |
| Return | Return to start (or to the loop start) |
| ← / → | Back / forward 5 s |
| - / = | Slower / faster (5 % steps) |
| ⌘↑ / ⌘↓ | Transpose up / down a semitone |
| ⌘0 | Reset speed and pitch |
| ⌘= / ⌘- | Zoom in / out |
| [ / ] | Set loop start / end at the playhead |
| L / ⇧L | Toggle loop / clear loop |
| ⌘O | Open a song |
| ⌘E | Export a playalong |

### Opening songs

MP3, M4A (AAC), WAV, AIFF, FLAC and CAF from the Files app, iCloud Drive or the Finder (also by
drag and drop onto the window). Largo doesn't copy songs: it keeps a bookmark to the original
file (it keeps working when the file is moved or renamed). Only files dropped onto Largo on the
iPad are copied, since iOS only lends them. Copy-protected Apple Music tracks can't be opened.

## How chord detection works

`LargoCore/Sources/LargoCore/ChordAnalyzer.swift`, run in the background when a song is opened:

1. Mixes to mono and downsamples to about 22 kHz.
2. Estimates the recording's tuning offset from A440 using spectral peaks.
3. Builds a log-compressed chromagram (energy of each of the 12 notes over time, ~93 ms frames)
   plus a bass chromagram.
4. Scores each frame against 60 chord templates (major, minor, 7, m7, maj7), allowing for overtones.
5. Smooths the result with Viterbi decoding so chords don't flicker. Silence is shown as "N.C.".
6. Finds the key by comparing the overall note balance to standard key profiles
   (Krumhansl–Schmuckler).

## How beat detection works

`LargoCore/Sources/LargoCore/BeatAnalyzer.swift` (after Ellis 2007, "Beat Tracking by Dynamic
Programming"):

1. Onset strength: rises in the log spectrogram, about 86 frames per second.
2. Tempo: autocorrelation of the onset curve, weighted toward ~120 BPM.
3. Beats: dynamic programming that favors strong onsets spaced close to the tempo.
4. Bars: picks 3/4 or 4/4 and the downbeat where chord changes and bass hits line up best.

## Project layout

- `Largo.xcodeproj` – the app: one multiplatform target for iOS/iPadOS 17+ and macOS 14+.
  Every file in `Largo/` is part of it automatically.
- `Largo/` – app code (SwiftUI). `AudioPlayer.swift` holds playback and state;
  `CompactPlayerView.swift` is the iPhone layout, `WidePlayerView.swift` the Mac/iPad layout.
- `LargoCore/` – local Swift package with the audio analysis (waveform, chords, key, beats) and
  its tests.
- `Largo-iOS-Info.plist` (background audio) and `Largo-macOS.entitlements` (file bookmarks) –
  kept outside `Largo/` so they aren't bundled as resources.
- `Design/` – scripts that generate assets:
  - `swift Design/make-app-icon.swift` – draws the app icon and writes all sizes into the asset catalog.
  - `./Design/make-demo-song.sh` – synthesizes the royalty-free demo song `Largo/LargoDemo.m4a`.
- `AppStore/` – store description, privacy policy, App Review notes and screenshots.

## Build & run

- App: open `Largo.xcodeproj`, scheme **Largo**, ⌘R.
- Tests: scheme **LargoCore**, ⌘U — or `cd LargoCore && swift test`.
- Previews: open `Largo/Previews.swift` (or any view file), ⌥⌘↩.
- Debug builds accept `-open /path/to/song` as a launch argument (scheme → Run → Arguments) to
  open a file at launch.
- From the command line (unsigned, for checking that it compiles):

  ```bash
  xcodebuild -project Largo.xcodeproj -scheme Largo -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
  xcodebuild -project Largo.xcodeproj -scheme Largo -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
  ```

## Release

Archive in Xcode (Product → Archive, once for "Any iOS Device" and once for "Any Mac"), then
Distribute App → App Store Connect. Each upload needs a higher build number. Privacy policy:
https://sourcesign.de/largo/privacy/
