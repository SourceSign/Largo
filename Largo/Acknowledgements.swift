import SwiftUI

/// Licenses of third-party work shipped with Largo. The MIT license requires its text to be
/// included with the app, so it's shown here word for word.
struct AcknowledgementsView: View {
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    #endif

    var body: some View {
        page
            // Opened from a small gray link: don't inherit its style.
            .font(.body)
            .foregroundStyle(.primary)
            .tint(.brand)
    }

    @ViewBuilder private var page: some View {
        #if os(iOS)
        NavigationStack {
            content
                .navigationTitle("Acknowledgements")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .foregroundStyle(Color.brand)
                    }
                }
        }
        #else
        content
            .frame(width: 520, height: 520)
        #endif
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Demucs")
                    .font(.title2.weight(.semibold))
                Text("Largo separates songs into instruments with the Demucs model (Hybrid Transformer Demucs, 6 sources), running on your device.")
                    .foregroundStyle(.secondary)
                Link("github.com/facebookresearch/demucs",
                     destination: URL(string: "https://github.com/facebookresearch/demucs")!)
                    .foregroundStyle(Color.brand)
                Text(Self.demucsLicense)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }

    static let demucsLicense = """
        MIT License

        Copyright (c) Meta Platforms, Inc. and affiliates.

        Permission is hereby granted, free of charge, to any person obtaining a copy \
        of this software and associated documentation files (the "Software"), to deal \
        in the Software without restriction, including without limitation the rights \
        to use, copy, modify, merge, publish, distribute, sublicense, and/or sell \
        copies of the Software, and to permit persons to whom the Software is \
        furnished to do so, subject to the following conditions:

        The above copyright notice and this permission notice shall be included in all \
        copies or substantial portions of the Software.

        THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR \
        IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, \
        FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE \
        AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER \
        LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, \
        OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE \
        SOFTWARE.
        """
}

/// Opens the acknowledgements: a window on the Mac, a sheet on iPhone and iPad.
struct AcknowledgementsButton: View {
    var title = "Acknowledgements"
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #else
    @State private var isPresented = false
    #endif

    var body: some View {
        #if os(macOS)
        Button(title) { openWindow(id: "acknowledgements") }
        #else
        Button(title) { isPresented = true }
            .sheet(isPresented: $isPresented) { AcknowledgementsView() }
        #endif
    }
}

#if DEBUG
#Preview("Acknowledgements") {
    AcknowledgementsView()
}
#endif
