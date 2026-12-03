public import FlowModuleUI
public import FlowPlayerAPI
public import SwiftUI

/// Playback, Video, and Subtitles menus and the window items, one per key binding; menu key equivalents make every
/// shortcut discoverable. The Subtitles menu starts with the subtitle track picker. A Modules menu holds the modules'
/// menus while any registers one.
///
/// ```swift
/// WindowGroup { … }.commands { PlayerCommands(player: player.api, moduleViews: player.moduleViews) }
/// ```
public struct PlayerCommands: Commands {
    @FocusedValue(\.playerModel) private var model
    private let player: (any PlayerAPI)?
    private let moduleViews: (any ModuleViewCatalog)?

    /// - Parameters:
    ///   - player: Its `bindings` make the items, which follow changes to input.conf and stay listed, disabled, while no
    ///     player has focus. None without a player.
    ///   - moduleViews: Their `menu` views become submenus of the Modules menu, in catalog order.
    public init(player: (any PlayerAPI)?, moduleViews: (any ModuleViewCatalog)? = nil) {
        self.player = player
        self.moduleViews = moduleViews
    }

    public var body: some Commands {
        let bindings = player?.bindings ?? []
        let subtitleBindings = bindings.filter(\.command.isSubtitleCommand)
        CommandMenu(Text("Playback", bundle: #bundle)) {
            items(bindings.filter(\.command.isPlaybackCommand))
        }
        CommandMenu(Text("Video", bundle: #bundle)) {
            items(bindings.filter(\.command.isVideoCommand))
        }
        CommandMenu(Text("Subtitles", bundle: #bundle)) {
            if let model {
                SubtitleTrackPicker(model: model)
                    .pickerStyle(.inline)
                Divider()
            }
            items(subtitleBindings)
        }
        CommandGroup(after: .toolbar) {
            items(bindings.filter(\.command.isWindowCommand))
        }
        if let menus = moduleViews?.views(at: .menu), !menus.isEmpty {
            CommandMenu(Text("Modules", bundle: #bundle)) {
                ForEach(menus) { menu in
                    // A module's title, not translated here.
                    Menu(menu.title) {
                        menu.makeView()
                    }
                }
            }
        }
    }

    private func items(_ bindings: [InputBinding]) -> some View {
        // A key has one binding, so it identifies the item.
        ForEach(Array(bindings.enumerated()), id: \.element.key) { index, binding in
            if index > 0, bindings[index - 1].command.menuGroup != binding.command.menuGroup {
                Divider()
            }
            BindingButton(binding: binding, model: model)
        }
    }
}
