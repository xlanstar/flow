import FlowSettingsAPI
import SwiftUI

/// The install confirmation sheet and the failure alert, while there is a `ModuleInstallModel`.
struct ModuleInstallPresentation: ViewModifier {
    let install: ModuleInstallModel?
    let name: (String) -> String

    func body(content: Content) -> some View {
        if let install {
            @Bindable var install = install
            content
                .sheet(isPresented: $install.isShowingConfirmation) {
                    ModuleInstallSheet(install: install, name: name)
                }
                .alert(
                    install.failure.map { Text(ModuleDescription.failureTitle($0)) } ?? Text(verbatim: ""),
                    isPresented: $install.isShowingFailure,
                    presenting: install.failure
                ) { _ in
                } message: { failure in
                    Text(failure.error.message)
                }
        } else {
            content
        }
    }
}
