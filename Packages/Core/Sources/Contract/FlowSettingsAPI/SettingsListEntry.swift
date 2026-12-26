public import FlowPlayerAPI

/// An entry of the list `UserSettings.update(list:_:)` writes.
public enum SettingsListEntry: Sendable, Equatable {
    /// The entry at this index of the list in the file, with `changes` to its members.
    case kept(Int, changes: PropertyObject = [:])
    case new(PropertyObject)
}
