import FlowSettingsAPI
public import SwiftUI

extension View {
    /// Shows `crashes`' notices as alerts (docs/architecture/modules.md#recovery).
    /// - Parameters:
    ///   - showModules: Opens the settings window at the Modules page.
    ///   - restartInSafeMode: Quits and opens Flow again in safe mode.
    public func crashNoticeAlert(
        _ crashes: CrashNoticeModel?,
        showModules: @escaping @MainActor () -> Void,
        restartInSafeMode: @escaping @MainActor () -> Void
    ) -> some View {
        modifier(CrashNoticeAlert(model: crashes, showModules: showModules, restartInSafeMode: restartInSafeMode))
    }
}

/// A module turned off, one to turn off, or safe mode to restart in.
struct CrashNoticeAlert: ViewModifier {
    let model: CrashNoticeModel?
    let showModules: @MainActor () -> Void
    let restartInSafeMode: @MainActor () -> Void

    func body(content: Content) -> some View {
        if let model {
            @Bindable var model = model
            content.alert(
                model.notice.map { Text(Self.title($0)) } ?? Text(verbatim: ""),
                isPresented: $model.isShowing,
                presenting: model.notice
            ) { notice in
                switch notice {
                case .moduleDisabled:
                    Button(action: showModules) { Text("Show Modules", bundle: #bundle) }
                    Button(role: .cancel) {} label: { Text("OK", bundle: #bundle) }
                case .moduleCrashed(let id, _):
                    Button(role: .destructive) { model.disable(id) } label: { Text("Turn Off", bundle: #bundle) }
                    Button(role: .cancel) {} label: { Text("Keep On", bundle: #bundle) }
                case .repeatedLaunchCrashes:
                    Button(action: restartInSafeMode) { Text("Restart in Safe Mode", bundle: #bundle) }
                    Button(role: .cancel) {} label: { Text("Continue", bundle: #bundle) }
                }
            } message: { notice in
                Text(Self.message(notice))
            }
        } else {
            content
        }
    }

    static func title(_ notice: CrashNotice) -> LocalizedStringResource {
        switch notice {
        case .moduleDisabled(_, let name): .flowUI("“\(name)” Was Turned Off")
        case .moduleCrashed(_, let name): .flowUI("Turn Off “\(name)”?")
        case .repeatedLaunchCrashes: .flowUI("Restart in Safe Mode?")
        }
    }

    static func message(_ notice: CrashNotice) -> LocalizedStringResource {
        switch notice {
        case .moduleDisabled: .flowUI("It made Flow quit unexpectedly while loading. You can turn it back on in Settings › Modules.")
        case .moduleCrashed: .flowUI("Flow quit unexpectedly while running this module’s code. You can turn it back on in Settings › Modules.")
        case .repeatedLaunchCrashes: .flowUI(
                "Flow quit unexpectedly soon after opening, more than once in a row. Safe mode opens Flow without third-party modules."
            )
        }
    }
}
