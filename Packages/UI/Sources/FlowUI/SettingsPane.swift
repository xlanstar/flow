import FlowModuleUI
import SwiftUI

/// A page of the settings window, picked in its sidebar.
enum SettingsPane: Hashable {
    case general
    case interface
    case video
    /// Shown while modules offer node types.
    case processing
    case audio
    case subtitles
    case shortcuts
    case mcp
    case modules
    /// A module's `UIPlacement.tab` view, by `ModuleView.id`.
    case module(String)

    /// The built-in pages in sidebar order.
    static let builtIn = SettingsPaneGroup.allCases.flatMap(\.panes)

    /// The sidebar's sections: module pages join Extensions, beside Modules; Processing only while modules offer node
    /// types or user shaders.
    static func sidebarGroups(offeringProcessing: Bool, modulePanes: [Self]) -> [(group: SettingsPaneGroup, panes: [Self])] {
        SettingsPaneGroup.allCases.map { group in
            var panes = offeringProcessing ? group.panes : group.panes.filter { $0 != .processing }
            if group == .extensions {
                panes += modulePanes
            }
            return (group, panes)
        }
    }

    /// `catalog` gives a module page its title; modules' titles are not translated here.
    @MainActor
    func title(in catalog: (any ModuleViewCatalog)?) -> Text {
        Text(verbatim: name(in: catalog))
    }

    /// The title as a string, for the search; `locale` as in `LocalizedStringResource.flowUI(_:locale:)`.
    @MainActor
    func name(in catalog: (any ModuleViewCatalog)?, locale: Locale = .current) -> String {
        let title: LocalizedStringResource
        switch self {
        case .general: title = .flowUI("General", locale: locale)
        case .interface: title = .flowUI("Interface", locale: locale)
        case .video: title = .flowUI("Video", locale: locale)
        case .processing: title = .flowUI("Processing", locale: locale)
        case .audio: title = .flowUI("Audio", locale: locale)
        case .subtitles: title = .flowUI("Subtitles", locale: locale)
        case .shortcuts: title = .flowUI("Shortcuts", locale: locale)
        // A protocol name, not translated.
        case .mcp: return "MCP"
        case .modules: title = .flowUI("Modules", locale: locale)
        case .module(let id): return catalog?.views(at: .tab).first { $0.id == id }?.title ?? id
        }
        return String(localized: title)
    }

    /// Outlined, as in Finder's sidebar.
    var systemImage: String {
        switch self {
        case .general: "gearshape"
        // A window with the control bar.
        case .interface: "rectangle.bottomthird.inset.filled"
        case .video: "film"
        // Nodes stacked into the pipeline.
        case .processing: "square.stack.3d.up"
        case .audio: "speaker.wave.2"
        case .subtitles: "captions.bubble"
        case .shortcuts: "keyboard"
        // For AI agents.
        case .mcp: "sparkles"
        case .modules: "puzzlepiece.extension"
        case .module: "puzzlepiece"
        }
    }
}

/// A titled section of the settings window's sidebar.
enum SettingsPaneGroup: CaseIterable {
    case player
    /// What plays: picture, sound and text.
    case media
    /// Who sends the player commands besides the controls: keys and AI agents.
    case control
    case extensions

    /// The built-in pages in sidebar order, which is also the order of search results: setting pages before Shortcuts,
    /// whose command titles match many words.
    var panes: [SettingsPane] {
        switch self {
        case .player: [.general, .interface]
        case .media: [.video, .processing, .audio, .subtitles]
        case .control: [.shortcuts, .mcp]
        case .extensions: [.modules]
        }
    }

    var title: Text {
        switch self {
        case .player: Text("Player", bundle: #bundle)
        case .media: Text("Media", bundle: #bundle)
        case .control: Text("Control", bundle: #bundle)
        case .extensions: Text("Extensions", bundle: #bundle)
        }
    }
}

// `SceneStorage` keeps the page shown as a string.
extension SettingsPane: RawRepresentable {
    private static let modulePrefix = "module:"

    init?(rawValue: String) {
        if let pane = Self.builtIn.first(where: { $0.rawValue == rawValue }) {
            self = pane
        } else if rawValue.hasPrefix(Self.modulePrefix) {
            self = .module(String(rawValue.dropFirst(Self.modulePrefix.count)))
        } else {
            return nil
        }
    }

    var rawValue: String {
        switch self {
        case .general: "general"
        case .interface: "interface"
        case .video: "video"
        case .processing: "processing"
        case .audio: "audio"
        case .subtitles: "subtitles"
        case .shortcuts: "shortcuts"
        case .mcp: "mcp"
        case .modules: "modules"
        case .module(let id): Self.modulePrefix + id
        }
    }
}
