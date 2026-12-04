import FlowModuleUI
import FlowPlayerAPI
import FlowSettingsAPI
import Foundation

/// The settings window's search (docs/settings.md#設定視窗): finds pages by their titles and their settings' titles, in
/// the app's language or English, or by settings.json key; shortcuts also by their key, typed whole.
@MainActor
struct SettingsSearch {
    /// A page found, with the titles of its settings that matched, to show under it.
    struct Result: Equatable {
        let pane: SettingsPane
        let matches: [String]
    }

    let model: SettingsModel
    let catalog: (any ModuleViewCatalog)?
    /// `.current` follows the app's language; others pick that language, for tests.
    var locale = Locale.current

    /// The pages of `panes` that match `query`, in order; nil while `query` is blank.
    func results(for query: String, in panes: [SettingsPane]) -> [Result]? {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return nil }
        return panes.compactMap { pane in
            var matches: [String] = []
            for entry in entries(of: pane) where entry.matches(query) && !matches.contains(entry.title) {
                matches.append(entry.title)
            }
            let page = Entry(title: pane.name(in: catalog, locale: locale), aliases: [pane.rawValue])
            return matches.isEmpty && !page.matches(query) ? nil : Result(pane: pane, matches: matches)
        }
    }

    private struct Entry {
        let title: String
        /// Also matched in part.
        var aliases: [String] = []
        /// Matched only whole.
        var keys: [String] = []

        func matches(_ query: String) -> Bool {
            ([title] + aliases).contains { $0.localizedStandardContains(query) }
                || keys.contains { $0.compare(query, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame }
        }
    }

    /// What each page shows; keep in step with the pages.
    private func entries(of pane: SettingsPane) -> [Entry] {
        switch pane {
        case .general:
            [setting("Playback Speed", PropertyKey<Double>.playbackRate.name), setting("Language"), setting("Settings File", "settings.json")]
        case .interface:
            [
                setting("Keep Video Aspect Ratio", PropertyKey<Bool>.windowKeepAspect.name),
                setting("Show Statistics", PropertyKey<Bool>.windowStatistics.name),
                setting("Show Thumbnails on the Seek Bar", PropertyKey<Bool>.windowThumbnails.name),
                setting("Control Bar"),
            ]
        case .video:
            [
                setting("Rotation", PropertyKey<Int>.videoRotate.name),
                setting("Brightness", PropertyKey<Int>.videoBrightness.name),
                setting("Contrast", PropertyKey<Int>.videoContrast.name),
                setting("Saturation", PropertyKey<Int>.videoSaturation.name),
                setting("Gamma", PropertyKey<Int>.videoGamma.name),
                setting("Scaler", PropertyKey<String>.renderScale.name),
                setting("Scaling Light", PropertyKey<ScaleLight>.renderScaleLight.name),
            ]
                + (model.offersSharpening ? [setting("Sharpen", PropertyKey<Int>.renderSharpen.name)] : [])
                + [
                    setting("HDR Tone Mapping", PropertyKey<String>.renderToneMap.name),
                    setting("Dither", PropertyKey<String>.renderDither.name),
                    setting("Video Sync", PropertyKey<VideoSync>.videoSync.name),
                ]
        case .processing:
            processingEntries
        case .audio:
            [
                setting("Volume", PropertyKey<Double>.audioVolume.name),
                setting("Mute", PropertyKey<Bool>.audioMute.name),
                setting("Normalize Loudness", PropertyKey<Bool>.audioNormalize.name),
                setting("Audio Passthrough", PropertyKey<Bool>.audioPassthrough.name),
            ]
        case .subtitles:
            [setting("Size", PropertyKey<Double>.subScale.name), setting("Position", PropertyKey<Int>.subPos.name)]
        case .shortcuts:
            Shortcut.list(bindings: model.player.bindings, defaults: model.settings.defaultBindings).map { shortcut in
                var title = shortcut.title
                title.locale = locale
                return Entry(
                    title: String(localized: title), aliases: [title.key],
                    keys: [shortcut.key.label(locale: locale), shortcut.key.description]
                )
            } + [setting("Key Bindings File", "input.conf")]
        case .mcp:
            [setting("Enable MCP Server", PropertyKey<Bool>.mcpEnabled.name), setting("Port", PropertyKey<Int>.mcpPort.name)]
        case .modules:
            // Modules' names and panels' titles are not translated.
            model.player.value(of: .modulesList).map { Entry(title: $0.name, aliases: [$0.id]) }
                + (catalog?.views(at: .settingsPanel).map { Entry(title: $0.title) } ?? [])
        case .module:
            []
        }
    }

    /// The Processing page's sections and the node types it offers; node types' titles come from their modules, already
    /// in the app's language.
    private var processingEntries: [Entry] {
        [setting("Preprocessing", PropertyKey<[PropertyObject]>.renderFrameNodes.name)]
            + model.player.value(of: .renderNodeTypes).filter(\.isAddable).map { type in
                var title = type.title
                title.locale = locale
                return Entry(title: String(localized: title))
            }
            + (catalog?.fileList(property: UserShaderEditor.name) == nil
                ? []
                : [setting("User Shaders", UserShaderEditor.name, UserShaderEditor.optionsName)])
    }

    /// A setting titled `key` in FlowUI's String Catalog, also found by its English title and `aliases`.
    private func setting(_ key: String.LocalizationValue, _ aliases: String...) -> Entry {
        let title = LocalizedStringResource.flowUI(key, locale: locale)
        return Entry(title: String(localized: title), aliases: [title.key] + aliases)
    }
}
