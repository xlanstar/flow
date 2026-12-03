import AppKit
public import SwiftUI

/// The About window (PLAT-04): the version, the copyright, and the license texts the app bundles, with where to get the
/// source of its LGPL libraries (THIRD_PARTY_NOTICES.md).
///
/// ```swift
/// Window("About Flow", id: "about") { AboutView(licenses: licenses, version: "1.2.0", copyright: copyright, sourceCode: url) }
/// ```
public struct AboutView: View {
    private let licenses: URL
    private let version: String
    private let copyright: String
    private let sourceCode: URL
    @State private var documents: [AboutDocument] = []
    @State private var selection = AboutDocument.Kind.license
    @Environment(\.openURL) private var openURL

    /// - Parameters:
    ///   - licenses: The folder of license texts, `Contents/Resources/Licenses`; Show License Files opens it.
    ///   - sourceCode: Where the LGPL libraries' source is, the release's page.
    public init(licenses: URL, version: String, copyright: String, sourceCode: URL) {
        self.licenses = licenses
        self.version = version
        self.copyright = copyright
        self.sourceCode = sourceCode
    }

    public var body: some View {
        VStack(spacing: 12) {
            header
            Picker(selection: $selection) {
                Text("License", bundle: #bundle).tag(AboutDocument.Kind.license)
                Text("Third-Party Notices", bundle: #bundle).tag(AboutDocument.Kind.thirdPartyNotices)
            } label: {
                Text("Document", bundle: #bundle)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            ScrollView {
                Text(documents.first { $0.kind == selection }?.text ?? AttributedString())
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(PlayerDesign.aboutTextPadding)
            }
            .background(.background.secondary, in: .rect(cornerRadius: PlayerDesign.aboutTextCornerRadius))
            HStack {
                Link(destination: sourceCode) {
                    Text("Source Code of FFmpeg and FriBidi (LGPL)", bundle: #bundle)
                }
                Spacer()
                Button {
                    openURL(licenses)
                } label: {
                    Text("Show License Files", bundle: #bundle)
                }
            }
        }
        .padding(PlayerDesign.aboutPadding)
        .frame(width: PlayerDesign.aboutSize.width, height: PlayerDesign.aboutSize.height)
        .task { documents = await AboutDocument.load(from: licenses) }
    }

    private var header: some View {
        HStack(spacing: 16) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: PlayerDesign.aboutIconSize, height: PlayerDesign.aboutIconSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                // The app name, not translated.
                Text(verbatim: "Flow")
                    .font(.title.bold())
                Text("Version \(version)", bundle: #bundle)
                    .foregroundStyle(.secondary)
                Text(copyright)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}
