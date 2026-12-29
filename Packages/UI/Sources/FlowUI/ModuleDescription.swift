import FlowPlayerAPI
import FlowSettingsAPI
import Foundation

/// How the Modules page and the install confirmation describe a third-party module.
enum ModuleDescription {
    /// `PlayerModule.source` and `PreparedModule.source` for users; GitHub repositories as their path.
    static func source(_ source: String) -> String {
        let gitHub = PlayerModule.gitHubSourcePrefix
        return switch source {
        case PlayerModule.fileSource: String(localized: .flowUI("File"))
        case PlayerModule.developmentSource: String(localized: .flowUI("Development (--module)"))
        case PlayerModule.catalogSource: String(localized: .flowUI("Community Modules"))
        default: source.hasPrefix(gitHub) ? "github.com/" + source.dropFirst(gitHub.count) : source
        }
    }

    /// The repository of a `source` that is one on GitHub.
    static func gitHubRepository(_ source: String) -> URL? {
        let prefix = PlayerModule.gitHubSourcePrefix
        return source.hasPrefix(prefix) ? URL(string: "https://github.com/" + source.dropFirst(prefix.count)) : nil
    }

    static func isGitHub(_ url: URL) -> Bool {
        url.host()?.lowercased() == "github.com"
    }

    /// A repository on GitHub as `owner/repo`, another without its scheme.
    static func repository(_ url: URL) -> String {
        // `path`, unlike `path()`, has no trailing slash.
        if isGitHub(url) { return String(url.path.drop { $0 == "/" }) }
        return (url.host() ?? "") + (url.port.map { ":\($0)" } ?? "") + url.path
    }

    /// Where `placement` puts the module among the others, which `name` gives a name by id; `nil` for `.last`, the
    /// default.
    static func placement(_ placement: ModulePlacement, name: (String) -> String) -> LocalizedStringResource? {
        switch placement {
        case .first: .flowUI("Tried before all other modules.")
        case .last: nil
        case .before(let id): .flowUI("Tried before \(name(id)).")
        case .after(let id): .flowUI("Tried after \(name(id)).")
        }
    }

    /// The confirmation's note for every module; permissions include those the user gave Flow in Privacy & Security.
    static let permissions: LocalizedStringResource = .flowUI("""
    Modules aren’t signed, and Flow can’t vouch for what they do. They run with Flow’s permissions, \
    including access you gave Flow to files, the camera, or the microphone.
    """)

    /// The confirmation's title.
    static func title(_ module: PreparedModule) -> LocalizedStringResource {
        switch module.change {
        case .install: .flowUI("Install “\(module.name)”?")
        case .upgrade: .flowUI("Update “\(module.name)”?")
        case .downgrade: .flowUI("Downgrade “\(module.name)”?")
        case .reinstall: .flowUI("Reinstall “\(module.name)”?")
        }
    }

    /// The confirmation's default button.
    static func action(_ change: PreparedModule.Change) -> LocalizedStringResource {
        switch change {
        case .install: .flowUI("Install")
        case .upgrade: .flowUI("Update")
        case .downgrade: .flowUI("Downgrade")
        case .reinstall: .flowUI("Reinstall")
        }
    }

    /// The bytes downloaded, of the total once known: “12.3 MB of 456 MB”.
    static func downloaded(_ progress: ModuleDownloadProgress, locale: Locale = .current) -> String {
        let format = ByteCountFormatStyle(style: .file, locale: locale)
        let received = format.format(progress.received)
        guard let total = progress.total else { return received }
        return String(localized: .flowUI("\(received) of \(format.format(total))", locale: locale))
    }

    /// The version, from the one installed if it changes; not translated.
    static func version(_ module: PreparedModule) -> String {
        switch module.change {
        case .upgrade(let from), .downgrade(let from): "\(from) → \(module.version)"
        case .install, .reinstall: module.version
        }
    }

    /// The alert's title.
    static func failureTitle(_ failure: ModuleInstallModel.Failure) -> LocalizedStringResource {
        switch failure {
        case .install: .flowUI("Can’t Install the Module")
        case .uninstall: .flowUI("Can’t Uninstall the Module")
        case .checkForUpdates: .flowUI("Can’t Check for Updates")
        }
    }
}
