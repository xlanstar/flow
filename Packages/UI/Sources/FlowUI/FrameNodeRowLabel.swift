import FlowPlayerAPI
import SwiftUI

/// A Preprocessing row's title, runtime, what playback measured, why it is skipped, and its bypass.
struct FrameNodeRowLabel: View {
    @Bindable var editor: FrameNodeEditor
    let index: Int
    /// `nil` if no module offers it.
    let type: PlayerNodeType?

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                // A type no module offers shows by its id, not translated.
                title
                if !details.isEmpty {
                    Text(verbatim: details.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let skipReason {
                    NodeProblemLabel(Text(skipReason))
                }
            }
            Spacer()
            Toggle(isOn: $editor[isBypassed: index]) {
                Text("Bypass", bundle: #bundle)
            }
            .toggleStyle(.checkbox)
            // Each row has one: the title tells them apart for VoiceOver and Voice Control.
            .accessibilityLabel(Text("Bypass \(title)", bundle: #bundle))
        }
    }

    private var title: Text {
        type.map { Text($0.title) } ?? Text(verbatim: editor.typeID(at: index))
    }

    private var statistics: FrameNodeStatistics? {
        editor.statistics.indices.contains(index) ? editor.statistics[index] : nil
    }

    /// The runtime, not translated as component ids, then what playback measured, if it ran.
    private var details: [String] {
        var details = type.map { [$0.runtime] } ?? []
        if let time = statistics?.timePerFrame {
            let text = (time / .milliseconds(1)).formatted(.number.precision(.fractionLength(1)))
            details.append(String(localized: "\(text) ms per frame", bundle: #bundle))
        }
        if let rate = statistics?.retimedFrameRate {
            let text = rate.formatted(.number.precision(.fractionLength(0...3)))
            details.append(String(localized: "Outputs \(text) fps", bundle: #bundle))
        }
        return details
    }

    /// No module offers the type, or playback reports why it bypassed or skips the node; not the user's bypass, which
    /// the checkbox shows.
    private var skipReason: LocalizedStringResource? {
        guard type != nil else { return .flowUI("Unavailable: no module offers this node.") }
        if let reason = statistics?.bypassReason { return .flowUI("Bypassed: \(reason)") }
        guard !editor[isBypassed: index] else { return nil }
        return statistics?.skipReason.map { .flowUI("Skipped: \($0)") }
    }
}
