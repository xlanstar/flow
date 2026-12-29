/// A crash of a past run for the app to tell the user about, once (docs/architecture/modules.md#recovery).
public enum CrashNotice: Sendable, Equatable {
    /// The module crashed Flow while loading, and is now in `modules.disabled`.
    case moduleDisabled(id: String, name: String)
    /// Flow crashed in the module's code; the user may add it to `modules.disabled`.
    case moduleCrashed(id: String, name: String)
    /// Flow crashed soon after launching, more than once in a row; the user may restart in safe mode.
    case repeatedLaunchCrashes
}
