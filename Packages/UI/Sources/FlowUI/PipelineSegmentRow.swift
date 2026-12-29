import SwiftUI

/// A Frame Graph segment in the Pipeline section: its nodes, runtime, time per frame, and output rate, or why the player
/// bypassed it.
struct PipelineSegmentRow: View {
    let segment: ProcessingPipeline.Segment

    var body: some View {
        VStack(alignment: .leading) {
            // Ids and runtimes are not translated (docs/architecture/player-api.md#localization).
            Text(verbatim: segment.nodes.joined(separator: ", "))
            Text(verbatim: details.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let reason = segment.bypassReason {
                NodeProblemLabel(Text("Bypassed: \(reason)", bundle: #bundle))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var details: [String] {
        var details = [segment.runtime]
        if let time = segment.timePerFrame {
            let text = (time / .milliseconds(1)).formatted(.number.precision(.fractionLength(1)))
            details.append(String(localized: "\(text) ms per frame", bundle: #bundle))
        }
        if let rate = segment.retimedFrameRate {
            let text = rate.formatted(.number.precision(.fractionLength(0...3)))
            details.append(String(localized: "Outputs \(text) fps", bundle: #bundle))
        }
        return details
    }
}
