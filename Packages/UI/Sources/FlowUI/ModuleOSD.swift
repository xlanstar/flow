import FlowModuleUI
import SwiftUI

/// The modules' OSD views (`UIPlacement.osd`) stacked over the video in catalog order, each filling it; one revoked with
/// its module goes away (docs/architecture/modules.md#module-ui).
struct ModuleOSD: View {
    let catalog: any ModuleViewCatalog

    var body: some View {
        ZStack {
            ForEach(catalog.views(at: .osd)) { osd in
                osd.makeView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
