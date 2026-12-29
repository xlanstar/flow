import SwiftUI

/// The Pipeline section (docs/settings.md#settings-window): read only, what runs on the current video in order, each Frame Graph
/// segment, then each Display Graph hook with its nodes, their pass or why they are left out. A list rather than a graph,
/// so VoiceOver and the keyboard read it row by row.
struct ProcessingPipelineSection: View {
    let pipeline: ProcessingPipeline

    var body: some View {
        Section {
            if !pipeline.hasVideo {
                Text("No video is playing.", bundle: #bundle)
                    .foregroundStyle(.secondary)
            } else if pipeline.segments.isEmpty, pipeline.skippedEntries.isEmpty, pipeline.hooks.isEmpty {
                Text("Only the built-in steps run on this video.", bundle: #bundle)
                    .foregroundStyle(.secondary)
            } else {
                if !pipeline.segments.isEmpty || !pipeline.skippedEntries.isEmpty {
                    header(Text("Frame Graph", bundle: #bundle))
                    ForEach(pipeline.segments.indices, id: \.self) { index in
                        PipelineSegmentRow(segment: pipeline.segments[index])
                    }
                    ForEach(pipeline.skippedEntries, id: \.entry) { entry in
                        PipelineSkippedEntryRow(entry: entry)
                    }
                }
                if !pipeline.hooks.isEmpty {
                    header(Text("Display Graph", bundle: #bundle))
                    ForEach(pipeline.hooks, id: \.hook) { hook in
                        PipelineHookRow(hook: hook, passCount: pipeline.passCount)
                    }
                }
            }
        } header: {
            Text("Pipeline", bundle: #bundle)
        } footer: {
            Text("Nodes are named by their ids. Updated every second while this page shows.", bundle: #bundle)
                .foregroundStyle(.secondary)
        }
    }

    private func header(_ title: Text) -> some View {
        title
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }
}
