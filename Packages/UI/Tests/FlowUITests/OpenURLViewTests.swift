@testable import FlowUI
import Foundation
import Testing

struct OpenURLViewTests {
    struct Entry: Sendable {
        var text: String
        /// `nil`: Open stays disabled.
        var url: String?
    }

    /// What Open accepts: a URL with a scheme in `playback.schemes` and a host (file URLs need none), trimmed.
    @Test(arguments: [
        Entry(text: " https://example.com/a.mp4\n", url: "https://example.com/a.mp4"),
        Entry(text: "HTTP://example.com/a.mkv", url: "HTTP://example.com/a.mkv"),
        Entry(text: "file:///Movies/a.mp4", url: "file:///Movies/a.mp4"),
        Entry(text: "example.com/a.mp4", url: nil),
        Entry(text: "ftp://example.com/a.mp4", url: nil),
        Entry(text: "https://", url: nil),
        Entry(text: "", url: nil),
    ])
    func acceptsURLsThePlayerOpens(_ entry: Entry) {
        let url = OpenURLView.url(from: entry.text, schemes: ["file", "http", "https"])
        #expect(url?.absoluteString == entry.url)
    }
}
