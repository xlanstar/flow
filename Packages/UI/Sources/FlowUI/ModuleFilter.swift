import FlowPlayerAPI
import Foundation

/// What the Modules page lists: its search and Filter menu.
struct ModuleFilter: Equatable {
    enum Installation {
        case installed, notInstalled
    }

    var query = ""
    /// `nil` lists both.
    var installation: Installation?
    var hidesBuiltIn = true

    /// `installation`'s menu items: turning one on turns the other off, and both may be off.
    subscript(isShowingOnly installation: Installation) -> Bool {
        get { self.installation == installation }
        set {
            if newValue {
                self.installation = installation
            } else if self.installation == installation {
                self.installation = nil
            }
        }
    }

    func includes(_ entry: ModuleListEntry) -> Bool {
        if hidesBuiltIn, entry.isBuiltIn { return false }
        if let installation, entry.isInstalled != (installation == .installed) { return false }
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || [entry.name, entry.id, entry.listed?.summary, entry.repository.map(ModuleDescription.repository)]
            .contains { $0?.localizedStandardContains(query) == true }
    }
}
