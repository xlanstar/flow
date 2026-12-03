public import Foundation

/// A license text the About window shows (PLAT-04).
public struct AboutDocument: Identifiable, Sendable, Equatable {
    public enum Kind: Sendable, CaseIterable {
        /// `LICENSE`: Flow's own.
        case license
        /// `THIRD_PARTY_NOTICES.md`: the bundled libraries and how the LGPL is met.
        case thirdPartyNotices

        var fileName: String {
            switch self {
            case .license: "LICENSE"
            case .thirdPartyNotices: "THIRD_PARTY_NOTICES.md"
            }
        }

        /// Plain text could read as Markdown emphasis.
        var isMarkdown: Bool { fileName.hasSuffix(".md") }
    }

    public let kind: Kind
    /// Markdown files render their links and emphasis; line breaks and alignment stay.
    public let text: AttributedString

    public var id: Kind { kind }

    /// Reads the documents in `directory` (the app's `Contents/Resources/Licenses`) off the main actor; a missing or
    /// unreadable one is left out.
    @concurrent
    public static func load(from directory: URL) async -> [Self] {
        Kind.allCases.compactMap { kind in
            guard let data = try? Data(contentsOf: directory.appending(path: kind.fileName)) else { return nil }
            let source = String(decoding: data, as: UTF8.self)
            let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            let markdown = kind.isMarkdown ? try? AttributedString(markdown: source, options: options) : nil
            return Self(kind: kind, text: markdown ?? AttributedString(source))
        }
    }
}
