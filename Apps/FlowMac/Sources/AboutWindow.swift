import FlowUI
import SwiftUI

/// The About window: Flow's license and the third-party notices bundled in `Contents/Resources/Licenses`
/// (THIRD_PARTY_NOTICES.md).
struct AboutWindow: Scene {
    static let id = "about"

    var body: some Scene {
        Window("About Flow", id: Self.id) {
            AboutView(
                licenses: Bundle.main.resourceURL?.appending(path: "Licenses") ?? Bundle.main.bundleURL,
                version: Self.version,
                copyright: Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String ?? "",
                sourceCode: Self.sourceCode
            )
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
    }

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    /// The release attaches the LGPL libraries' source (THIRD_PARTY_NOTICES.md); builds that are no
    /// release (0.0.0) link to every release.
    private static var sourceCode: URL {
        let releases = URL(string: "https://github.com/xlanstar/flow/releases")
        let tag = version == "0.0.0" ? nil : URL(string: "https://github.com/xlanstar/flow/releases/tag/v\(version)")
        // swiftlint:disable:next force_unwrapping - a constant, valid URL
        return tag ?? releases!
    }
}
