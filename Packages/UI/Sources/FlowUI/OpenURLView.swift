public import Foundation
public import SwiftUI

/// File › Open URL… and the welcome window's: asks for a URL to play, whose scheme is one of `schemes`
/// (`playback.schemes`). Present it as a sheet:
///
/// ```swift
/// .sheet(isPresented: $isOpenURLPresented) {
///     OpenURLView(schemes: player.value(of: .playbackSchemes), open: app.open)
/// }
/// ```
public struct OpenURLView: View {
    private let schemes: [String]
    private let open: (URL) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    /// - Parameter open: Opens the URL; called after the sheet is dismissed.
    public init(schemes: [String], open: @escaping (URL) -> Void) {
        self.schemes = schemes
        self.open = open
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField(text: $text, prompt: Text(verbatim: "https://example.com/movie.mp4")) {
                        Text("URL", bundle: #bundle)
                    }
                    .onSubmit(submit)
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, url == nil {
                        Label {
                            Text("Enter a URL that starts with \(schemes.map { "\($0)://" }.formatted(.list(type: .or))).", bundle: #bundle)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.yellow)
                        }
                        .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Open URL", bundle: #bundle)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button(role: .cancel) {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: #bundle)
                }
                .keyboardShortcut(.cancelAction)
                Button(action: submit) {
                    Text("Open", bundle: #bundle)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(url == nil)
            }
            .padding([.horizontal, .bottom])
        }
        .frame(width: PlayerDesign.openURLWidth)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var url: URL? { Self.url(from: text, schemes: schemes) }

    private func submit() {
        guard let url else { return }
        dismiss()
        open(url)
    }

    /// `text` trimmed as a URL whose scheme is in `schemes`, with a host unless it is a file URL; `nil` otherwise.
    static func url(from text: String, schemes: [String]) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), schemes.contains(scheme),
              url.isFileURL || url.host(percentEncoded: false)?.isEmpty == false
        else { return nil }
        return url
    }
}
