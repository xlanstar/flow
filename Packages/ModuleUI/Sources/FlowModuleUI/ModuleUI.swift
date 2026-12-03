public import AppKit
public import FlowModuleAPI
public import FlowPlayerAPI
public import SwiftUI

/// Where a module's view shows (docs/architecture/modules.md#module-ui).
public enum UIPlacement: String, Sendable, Hashable, CaseIterable {
    /// A page of its own in the settings window's sidebar, after the built-in ones.
    case tab
    /// A section of the settings window's Modules page.
    case settingsPanel
    /// A submenu of the Modules menu; its content shows as menu items.
    case menu
    /// Over the video while media is open, under the controls; takes no clicks.
    case osd
}

/// A view a module registered; frontends make it only when they show it.
public struct ModuleView: Identifiable {
    /// `<module id>/<name>`, unique.
    public let id: String
    /// The module that registered it.
    public let module: String
    public let placement: UIPlacement
    /// For the page, panel, or menu that holds it.
    public let title: String
    private let make: @MainActor () -> AnyView

    public init(module: String, name: String, placement: UIPlacement, title: String, make: @escaping @MainActor () -> AnyView) {
        id = module + "/" + name
        self.module = module
        self.placement = placement
        self.title = title
        self.make = make
    }

    /// Calls the module's closure; only while shown.
    @MainActor
    public func makeView() -> AnyView {
        make()
    }
}

/// A module's views, file importers, and file lists, through `ModuleContext.ui`; revoked with the module, which closes
/// the views shown.
@MainActor
public protocol UIRegistry {
    /// `name` is unique within the module; `view` is called on the main actor each time a frontend shows it.
    /// Throws `.duplicate` for a name taken, `.revoked` after the module is deactivated.
    func register(_ placement: UIPlacement, name: String, title: String, view: @escaping @MainActor () -> AnyView) throws(RegistrationError)
    /// One per node type and parameter; throws `.duplicate` for a pair taken, `.revoked` after the module is deactivated.
    func register(_ importer: NodeFileImporter) throws(RegistrationError)
    /// One per Property; throws `.duplicate` for a Property taken, `.revoked` after the module is deactivated.
    func register(_ list: ModuleFileList) throws(RegistrationError)
}

extension UIRegistry {
    public func register(
        _ placement: UIPlacement,
        name: String,
        title: String,
        @ViewBuilder view: @escaping @MainActor () -> some View
    ) throws(RegistrationError) {
        try register(placement, name: name, title: title) { AnyView(view()) }
    }

    /// For a module that can only hand over an `NSView`, e.g. through a C ABI: wrapped in `NSViewRepresentable`, so
    /// frontends show it like any other view.
    public func register(
        _ placement: UIPlacement,
        name: String,
        title: String,
        nsView: @escaping @MainActor () -> NSView
    ) throws(RegistrationError) {
        try register(placement, name: name, title: title) { AnyView(HostedNSView(make: nsView)) }
    }
}

extension ModuleContext {
    /// The module's views (`FlowModuleUI`); `.unavailable` where the host shows none.
    public var ui: any UIRegistry {
        get throws(RegistrationError) { try registry((any UIRegistry).self) }
    }
}

/// The views, file importers, and file lists modules registered, for frontends: views in module preference order, then
/// registration order, and observable, so a view revoked with its module disappears from what shows it.
@MainActor
public protocol ModuleViewCatalog: AnyObject, Observable {
    var views: [ModuleView] { get }
    /// The importers modules registered; each refreshes `render.node-types` after an import.
    var fileImporters: [NodeFileImporter] { get }
    var fileLists: [ModuleFileList] { get }
    /// Refreshes `render.node-types` once a module changed the files a node type lists other than through an importer,
    /// e.g. its tab removed one; what `NodeFilesChangedAction` calls.
    func nodeFilesChanged()
}

extension ModuleViewCatalog {
    public func views(at placement: UIPlacement) -> [ModuleView] {
        views.filter { $0.placement == placement }
    }

    public func fileImporter(nodeType: String, parameter: String) -> NodeFileImporter? {
        fileImporters.first { $0.nodeType == nodeType && $0.parameter == parameter }
    }

    /// The list of the files `property` names, e.g. `render.user-shaders`.
    public func fileList(property: String) -> ModuleFileList? {
        fileLists.first { $0.property == property }
    }
}

/// An `NSView` from a module as a SwiftUI view.
private struct HostedNSView: NSViewRepresentable {
    let make: @MainActor () -> NSView

    func makeNSView(context: Context) -> NSView {
        make()
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

/// Saves a savable setting in the user's settings file, as the settings window's own pages do; the frontend shows why a
/// write fails. A module's `tab` and `settingsPanel` views read it from the environment: `PlayerAPI.set` changes only
/// the running value, which the settings file does not keep.
///
/// ```swift
/// @Environment(\.saveSetting) private var saveSetting
/// saveSetting?(PropertyKey<String>("example.path"), to: path)
/// ```
public struct SaveSettingAction: Sendable {
    private let save: @MainActor @Sendable (String, PropertyValue) -> Void

    public init(_ save: @escaping @MainActor @Sendable (_ name: String, _ value: PropertyValue) -> Void) {
        self.save = save
    }

    @MainActor
    public func callAsFunction<Value>(_ key: PropertyKey<Value>, to value: Value) {
        save(key.name, value.propertyValue)
    }
}

/// Refreshes `render.node-types` after a module's view changed the files a node type lists (`NodeType.files(for:)`),
/// e.g. its tab imported or removed a script; an import through a `NodeFileImporter` needs none. A module's `tab` and
/// `settingsPanel` views read it from the environment.
///
/// ```swift
/// @Environment(\.nodeFilesChanged) private var nodeFilesChanged
/// nodeFilesChanged?()
/// ```
public struct NodeFilesChangedAction: Sendable {
    private let refresh: @MainActor @Sendable () -> Void

    public init(_ refresh: @escaping @MainActor @Sendable () -> Void) {
        self.refresh = refresh
    }

    @MainActor
    public func callAsFunction() {
        refresh()
    }
}

extension EnvironmentValues {
    /// `nil` where the frontend keeps no settings file: show such settings read-only.
    @Entry public var saveSetting: SaveSettingAction?
    /// `nil` where no frontend lists node types.
    @Entry public var nodeFilesChanged: NodeFilesChangedAction?
}
