public import FlowModuleUI
public import FlowPlayerAPI
public import FlowSettingsAPI
public import SwiftUI

/// The settings window: an editor of `settings.json` (docs/settings.md), laid out like System Settings, with pages picked
/// in a sidebar. Edits write the file at once, keeping its comments and order; edits in another editor show here once
/// saved. The search field atop the sidebar narrows it to the pages with matching settings.
///
/// ```swift
/// Settings { SettingsView(settings: player.settings!, player: player.api, moduleViews: player.moduleViews) }
/// ```
public struct SettingsView: View {
    @State private var model: SettingsModel
    private let moduleViews: (any ModuleViewCatalog)?
    private let moduleInstall: ModuleInstallModel?
    private let restart: (@MainActor () -> Void)?
    @SceneStorage("SettingsPane") private var selection: SettingsPane = .general
    @State private var query = ""

    /// - Parameters:
    ///   - player: Read only, for what settings.json cannot tell, such as `modules.list`.
    ///   - moduleViews: Their `settingsPanel` views show in the Modules page, their `tab` views as pages after it.
    ///   - moduleInstall: Installs third-party modules in the Modules page, which shows once it prepares one or
    ///     `showModulesPage()`.
    ///   - restart: Quits and opens the app again; the Modules page offers it once a module needs a restart.
    public init(
        settings: any UserSettings,
        player: any PlayerAPI,
        moduleViews: (any ModuleViewCatalog)? = nil,
        moduleInstall: ModuleInstallModel? = nil,
        restart: (@MainActor () -> Void)? = nil
    ) {
        _model = State(initialValue: SettingsModel(settings: settings, player: player))
        self.moduleViews = moduleViews
        self.moduleInstall = moduleInstall
        self.restart = restart
    }

    public var body: some View {
        NavigationSplitView {
            sidebar
                // The sidebar always shows, as in System Settings.
                .toolbar(removing: .sidebarToggle)
                // Both columns are sized: the sidebar's width alone was ignored.
                .navigationSplitViewColumnWidth(PlayerDesign.settingsSidebarWidth)
        } detail: {
            SettingsPaneView(model: model, pane: selection, catalog: moduleViews, moduleInstall: moduleInstall, restart: restart)
                .navigationSplitViewColumnWidth(PlayerDesign.settingsWindowWidth - PlayerDesign.settingsSidebarWidth)
        }
        .searchable(text: $query, placement: .sidebar)
        .onChange(of: query, showFirstResult)
        .frame(width: PlayerDesign.settingsWindowWidth)
        .frame(minHeight: PlayerDesign.settingsWindowMinHeight)
        .onChange(of: modulePanes, initial: true, showAvailablePane)
        .onChange(of: offersProcessing, initial: true, showAvailablePane)
        // A `.flowmodule` opened in Finder confirms its install here.
        .onChange(of: moduleInstall?.isShowingConfirmation == true, initial: true) { if $1 { selection = .modules } }
        .onChange(of: moduleInstall?.isModulesPageRequested == true, initial: true) {
            guard $1 else { return }
            selection = .modules
            moduleInstall?.isModulesPageRequested = false
        }
        .alert(Text("Can’t Save the Setting", bundle: #bundle), isPresented: $model.isShowingError, presenting: model.errorMessage) { _ in
        } message: { message in
            Text(message)
        }
    }

    private var sidebar: some View {
        let results = searchResults
        return List(selection: $selection) {
            if let results {
                ForEach(results, id: \.pane) { result in
                    SettingsPaneLabel(pane: result.pane, catalog: moduleViews, matches: result.matches)
                }
            } else {
                ForEach(sidebarGroups, id: \.group) { group, panes in
                    Section {
                        ForEach(panes, id: \.self) { pane in
                            SettingsPaneLabel(pane: pane, catalog: moduleViews)
                        }
                    } header: {
                        group.title
                    }
                }
            }
        }
        .overlay {
            if results?.isEmpty == true {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    private var searchResults: [SettingsSearch.Result]? {
        SettingsSearch(model: model, catalog: moduleViews).results(for: query, in: sidebarPanes)
    }

    /// The page shown stays while it matches; otherwise the first page found shows, so typing alone reaches a setting.
    private func showFirstResult() {
        guard let results = searchResults, !results.contains(where: { $0.pane == selection }), let first = results.first else { return }
        selection = first.pane
    }

    private var sidebarGroups: [(group: SettingsPaneGroup, panes: [SettingsPane])] {
        SettingsPane.sidebarGroups(offeringProcessing: offersProcessing, modulePanes: modulePanes)
    }

    private var sidebarPanes: [SettingsPane] {
        sidebarGroups.flatMap(\.panes)
    }

    private var offersProcessing: Bool {
        model.player.value(of: .renderNodeTypes).contains { $0.graph == .frame } || moduleViews?.fileLists.isEmpty == false
    }

    private var modulePanes: [SettingsPane] {
        moduleViews?.views(at: .tab).map { .module($0.id) } ?? []
    }

    /// A module page closes with its module, or was saved before the module went away; Processing closes once no
    /// module offers node types or user shaders.
    private func showAvailablePane() {
        if !sidebarPanes.contains(selection) {
            selection = .general
        }
    }
}
