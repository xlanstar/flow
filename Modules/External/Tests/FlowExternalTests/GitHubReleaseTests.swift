@testable import FlowExternal
import FlowModuleFormat
import Foundation
import Testing

/// The GitHub URLs `ExternalModuleInstaller` installs from (docs/architecture/modules.md#installation).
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
        URLCase(url: download, reference: URL(string: download).map { .asset($0) }),
        URLCase(url: "https://github.com/Example/Synthetic/tree/main/Modules/AV1", reference: .folder(ref: "main", path: "Modules/AV1")),
        URLCase(url: "https://github.com/Example/Synthetic/tree/v1.0.0", reference: .folder(ref: "v1.0.0", path: "")),
        // A ref is one segment: a branch with `/` reads as the start of the path (docs/module-sdk.md#publish).
        URLCase(url: "https://github.com/Example/Synthetic/tree/feature/x/Modules/AV1", reference: .folder(ref: "feature", path: "x/Modules/AV1")),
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
        URLCase(url: "https://github.com/Example/Synthetic/tree"),
        URLCase(url: "https://github.com/Example/Synthetic/tree/main/../../evil"),
        URLCase(url: "https://github.com/Example/Synthetic/tree/main/Modules%2F..%2F.."),
    ])
    func readsURLs(_ urlCase: URLCase) throws {
        let release = try GitHubRelease(#require(URL(string: urlCase.url)))
        #expect(release?.reference == urlCase.reference)
        if release != nil { #expect(release?.source == "github:example/synthetic", "Lowercased: GitHub matches either case") }
    }

    struct NameCase: Sendable, CustomTestStringConvertible {
        var name: String
        /// `nil`: not `<id>-<version>.flowmodule`.
        var id: String?
        var version: String?

        var testDescription: String {
            name
        }
    }

    @Test(arguments: [
        NameCase(name: "com.example.av1-1.2.0.flowmodule", id: "com.example.av1", version: "1.2.0"),
        NameCase(name: "com.example.av1-decoder-1.2.0-beta.1.FlowModule", id: "com.example.av1-decoder", version: "1.2.0-beta.1"),
        NameCase(name: "com.example.av1-1.2.0+build.5.flowmodule", id: "com.example.av1", version: "1.2.0+build.5"),
        NameCase(name: "synthetic.flowmodule"),
        NameCase(name: "com.example.av1.flowmodule"),
        NameCase(name: "com.example.av1-v1.2.0.flowmodule"),
        NameCase(name: "av1-1.2.0.flowmodule"),
        NameCase(name: "dev.lanstar.flow.av1-1.2.0.flowmodule"),
    ])
    func readsAssetNames(_ nameCase: NameCase) throws {
        let asset = try GitHubRelease.Asset(name: nameCase.name, url: #require(URL(string: "https://github.com/a/b/releases/download/t/x")))
        #expect(asset.id == nameCase.id)
        if let id = nameCase.id { #expect(asset.version(of: id)?.description == nameCase.version) }
    }

    /// With the id known, the name splits after it, not at the first `-` that leaves both valid.
    @Test func readsAssetNamesOfAKnownID() throws {
        let asset = try GitHubRelease.Asset(
            name: "com.example.x-1.0.0-2.0.0.flowmodule", url: #require(URL(string: "https://github.com/a/b/releases/download/t/x"))
        )
        #expect(asset.id == "com.example.x")
        #expect(asset.version(of: "com.example.x-1.0.0")?.description == "2.0.0")
        #expect(asset.version(of: "com.example.y") == nil)
    }

    @Test func readsSources() {
        #expect(GitHubRelease(source: "github:example/synthetic")?.reference == .latest)
        #expect(GitHubRelease(source: "github:example/synthetic")?.source == "github:example/synthetic")
        #expect(GitHubRelease(source: "github:example/synthetic/releases/tag/v1.0.0") == nil)
        #expect(GitHubRelease(source: "file") == nil)
    }
}
