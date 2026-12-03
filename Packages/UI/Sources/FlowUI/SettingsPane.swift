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

    /// The built-in pages in sidebar order, grouped as the sidebar's sections; module pages follow the last group.
    static let groups: [[Self]] = [
        [.general, .interface],
        [.video, .processing, .audio, .subtitles],
        [.shortcuts],
        [.mcp, .modules],
    ]

    /// The sidebar's groups: `groups` with module pages joining the last, beside Modules; Processing only while
    /// modules offer node types or user shaders.
    static func sidebarGroups(offeringProcessing: Bool, modulePanes: [Self]) -> [[Self]] {
        var groups = offeringProcessing ? groups : groups.map { $0.filter { $0 != .processing } }
        groups[groups.count - 1] += modulePanes
        return groups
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

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .interface: "macwindow"
        case .video: "tv"
        case .processing: "camera.filters"
        case .audio: "speaker.wave.2.fill"
        case .subtitles: "captions.bubble.fill"
        case .shortcuts: "keyboard"
        case .mcp: "network"
        case .modules: "puzzlepiece.extension"
        case .module: "puzzlepiece"
        }
    }

    /// Behind the symbol, as in System Settings; dark enough for the white symbol.
    var tint: Color {
        switch self {
        case .general, .shortcuts: .gray
        case .interface: .blue
        case .video: .indigo
        case .processing: .green
        case .audio: .pink
        case .subtitles: .orange
        case .mcp: .teal
        case .modules, .module: .purple
        }
    }
}

// `SceneStorage` keeps the page shown as a string.
extension SettingsPane: RawRepresentable {
    private static let modulePrefix = "module:"
    private static let builtIn = groups.flatMap(\.self)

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
