import SwiftUI

/// An entry of `render.frame-nodes` left out of the Frame Graph, in the Pipeline section.
struct PipelineSkippedEntryRow: View {
    let entry: ProcessingPipeline.SkippedEntry

    var body: some View {
        VStack(alignment: .leading) {
            Text(verbatim: entry.id)
            if entry.isUserBypass {
                Label {
                    Text("Bypassed", bundle: #bundle)
                } icon: {
                    Image(systemName: "minus.circle")
                        .accessibilityHidden(true)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                NodeProblemLabel(Text("Skipped: \(entry.reason)", bundle: #bundle))
            }
        }
        .accessibilityElement(children: .combine)
    }
}
