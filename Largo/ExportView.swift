import SwiftUI
import LargoCore
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

/// Exports the song or a loop as an audio file to play along to, with the speed, key and mix it has now.
struct ExportView: View {
    @ObservedObject var player: AudioPlayer
    @Environment(\.dismiss) private var dismiss

    private enum Phase: Equatable { case ready, exporting(Double), done(URL) }
    @State private var phase = Phase.ready
    @State private var task: Task<Void, Never>?
    @State private var scope = AudioPlayer.MixScope.song
    @State private var repeats = 8
    @State private var error: String?

    private var playalong: Playalong? { player.playalong(of: scope, repeats: repeats) }
    private var isExporting: Bool { if case .exporting = phase { true } else { false } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Export", selection: $scope) {
                        ForEach(player.mixScopes, id: \.scope) { Text($0.title).tag($0.scope) }
                    }
                    if scope != .song {
                        Stepper(value: $repeats, in: 1...100) {
                            LabeledContent("Repeat", value: "\(repeats)×")
                        }
                    }
                }
                .disabled(isExporting)
                Section {
                    LabeledContent("Speed", value: "\(Int((player.rate * 100).rounded())) %")
                    LabeledContent("Key", value: key)
                    if !player.stems.isEmpty { LabeledContent("Mix") { Text(mix).multilineTextAlignment(.trailing) } }
                    LabeledContent("Length", value: clock(playalong?.duration ?? 0))
                } footer: {
                    Text(player.stemProgress == nil
                         ? "The file sounds the way the song plays now. Change speed, key and mix in the player."
                         : "The song is still being separated into instruments. You can export it when that's done.")
                }
                Section { action }
            }
            .formStyle(.grouped)
            .navigationTitle("Export Playalong")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isDone ? "Done" : "Cancel") { dismiss() }
                        .foregroundStyle(Color.brand)
                }
            }
        }
        .tint(.brand)
        #if os(macOS)
        .frame(width: 420, height: 500)
        #else
        .presentationDetents([.large])
        #endif
        .onAppear {
            // The loop being practiced, or else the whole song.
            if player.loopEnabled && player.hasValidLoop { scope = .activeLoop }
        }
        .onChange(of: scope) { phase = .ready }
        .onChange(of: repeats) { phase = .ready }
        .onDisappear { task?.cancel() }
        .alert("Export failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: {
            Text(error ?? "")
        }
    }

    private var isDone: Bool { if case .done = phase { true } else { false } }

    @ViewBuilder private var action: some View {
        switch phase {
        case .ready:
            Button("Export", systemImage: "waveform", action: export)
                .foregroundStyle(Color.brand)
                .disabled(playalong == nil || player.stemProgress != nil)
        case .exporting(let progress):
            ProgressView(value: progress) { Text("Exporting…") }
        case .done(let url):
            #if os(macOS)
            Button("Save…", systemImage: "square.and.arrow.down") { save(url) }
                .foregroundStyle(Color.brand)
            #endif
            ShareLink(item: url) { Label("Share…", systemImage: "square.and.arrow.up") }
                .foregroundStyle(Color.brand)
        }
    }

    private func export() {
        guard let playalong else { return }
        phase = .exporting(0)
        task = Task {
            // Detached: rendering keeps a processor core busy. Cancelled along with this task.
            let work = Task.detached(priority: .userInitiated) {
                try await PlayalongExporter.export(playalong) { progress in
                    Task { @MainActor in
                        if case .exporting(let shown) = phase, progress > shown { phase = .exporting(progress) }
                    }
                }
            }
            do {
                let url = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                phase = .done(url)
            } catch is CancellationError {
                phase = .ready
            } catch {
                phase = .ready
                self.error = error.localizedDescription
            }
        }
    }

    #if os(macOS)
    private func save(_ url: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent
        panel.allowedContentTypes = [.mpeg4Audio]
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            // The panel has already asked whether to replace an existing file.
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: url, to: destination)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
    #endif

    // MARK: What the file will sound like

    private var key: String {
        var parts = [player.displayKey?.name ?? (player.semitones == 0 ? "Original" : "")]
        if player.semitones != 0 { parts.append(player.semitones > 0 ? "(+\(player.semitones))" : "(−\(-player.semitones))") }
        if player.cents != 0 { parts.append(player.cents > 0 ? "+\(player.cents) cents" : "−\(-player.cents) cents") }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// "Without Drums, Guitar", and which loops differ from that.
    private var mix: String {
        if !player.soloedStems.isEmpty { return "Only " + names(player.soloedStems) }
        switch scope {
        case .song:
            return describe(player.songMix) + ownMixes(from: 0, to: player.duration)
        case .activeLoop:
            if let mix = player.loopMix { return describe(mix) }
        case .loop(let id):
            if let mix = player.otherLoops.first(where: { $0.id == id })?.mix { return describe(mix) }
        }
        // A loop without its own mix plays with the song's, except where other loops have theirs.
        return describe(player.songMix) + (playalong.map { ownMixes(from: $0.start, to: $0.end) } ?? "")
    }

    /// The loops in this part of the song that have their own mix.
    private func ownMixes(from start: Double, to end: Double) -> String {
        var titles = player.otherLoops.filter { $0.mix != nil && $0.start < end && $0.end > start }
            .sorted { $0.start < $1.start }.map { player.loopTitle($0) }
        if player.loopMix != nil, let a = player.loopStart, let b = player.loopEnd, a < end, b > start {
            titles.append(player.loopTitle(nil))
        }
        return titles.isEmpty ? "" : "\nOwn mix in " + titles.joined(separator: ", ")
    }

    private func describe(_ mix: StemMix) -> String {
        if mix.isOriginal { return "All instruments" }
        let silent = Set(player.stems.filter { mix.muted.contains($0) || mix.volume(of: $0) == 0 })
        return silent.isEmpty ? "Own levels" : "Without " + names(silent)
    }

    private func names(_ stems: Set<String>) -> String {
        Instrument.ordered(Array(stems)).map(\.name).joined(separator: ", ")
    }
}

#if DEBUG
#Preview("Export") {
    ExportView(player: PreviewData.player())
}
#endif
