import SwiftUI

/// How far a recent file resumes. Shapes rather than `ProgressView`, which puts an `NSProgressIndicator` in every row.
struct ResumeBar: View {
    /// 0...1.
    let progress: Double
    let width: Double
    /// A selected row's fill: the tint would vanish into the selection.
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let height = PlayerDesign.resumeBarHeight
        Capsule()
            .fill(.quaternary)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                    // At least a dot: a file stopped early still shows it resumes.
                    .frame(width: max(width * progress, height))
            }
            .frame(width: width, height: height)
            .accessibilityHidden(true)
    }
}
