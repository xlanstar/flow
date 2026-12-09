@testable import FlowExternal
import Foundation
import Testing

/// The GitHub URLs `ExternalModuleInstaller` installs from (docs/architecture/modules.md#安裝).
struct GitHubReleaseTests {
    struct URLCase: Sendable, CustomTestStringConvertible {
        var url: String
        /// `nil`: not taken.
        var reference: GitHubRelease.Reference?

        var testDescription: String {
            url
        }
    }

    static let download = "https://github.com/Example/Synthetic/releases/download/v1.0.0/synthetic.flowmodule"

    @Test(arguments: [
        URLCase(url: "https://github.com/Example/Synthetic", reference: .latest),
        URLCase(url: "https://GitHub.com/Example/Synthetic/", reference: .latest),
        URLCase(url: "https://github.com/Example/Synthetic/releases/tag/v1.0.0", reference: .tag("v1.0.0")),
        URLCase(url: "https://github.com/Example/Synthetic/releases/tag/release/1.0", reference: .tag("release/1.0")),
        URLCase(url: download, reference: URL(string: download).map { .asset(tag: "v1.0.0", $0) }),
        URLCase(url: "http://github.com/Example/Synthetic"),
        URLCase(url: "https://example.com/Example/Synthetic"),
        URLCase(url: "https://github.com/Example"),
        URLCase(url: "https://github.com/Example/Synthetic/issues"),
        URLCase(url: "https://github.com/Example/Synthetic/releases/tag"),
        URLCase(url: "https://github.com/Example/Synthetic/releases/download/v1.0.0/synthetic.zip"),
        URLCase(url: "https://github.com/Exa_mple/Synthetic"),
        URLCase(url: "https://github.com/Example/.."),
        // Out of the repository's paths, yet recorded as its source.
        URLCase(url: "https://github.com/Example/Synthetic/releases/tag/.."),
        URLCase(url: "https://github.com/Example/Synthetic/releases/tag/../../../../evil/repo/releases/latest"),
        URLCase(url: "https://github.com/Example/Synthetic/releases/tag/a%2F.."),
        URLCase(url: "https://github.com/Example/Synthetic/releases/download/../x/y.flowmodule"),
        URLCase(url: "https://github.com/Example/Synthetic/releases/download/v1.0.0/.flowmodule"),
    ])
    func readsURLs(_ urlCase: URLCase) throws {
        let release = try GitHubRelease(#require(URL(string: urlCase.url)))
        #expect(release?.reference == urlCase.reference)
        if release != nil { #expect(release?.source == "github:example/synthetic", "Lowercased: GitHub matches either case") }
    }

    @Test func readsSources() {
        #expect(GitHubRelease(source: "github:example/synthetic")?.reference == .latest)
        #expect(GitHubRelease(source: "github:example/synthetic")?.source == "github:example/synthetic")
        #expect(GitHubRelease(source: "github:example/synthetic/releases/tag/v1.0.0") == nil)
        #expect(GitHubRelease(source: "file") == nil)
    }
}
