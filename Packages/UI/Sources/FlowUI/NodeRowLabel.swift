import FlowPlayerAPI
import SwiftUI

/// A node row's checkbox, which turns the node on and off, its title, where it comes from, what playback measured, and
/// why it has no effect; at the trailing edge the hooks it runs at. As wide as the row, so every row and its highlight
/// reach the list's edge.
struct NodeRowLabel: View {
    @Bindable var editor: NodeListEditor
    let index: Int
    /// `nil` if no module offers it.
    let type: PlayerNodeType?
    let tags: [String]

    var body: some View {
        HStack {
            Toggle(isOn: $editor[isOn: index]) {
                Text("Use \(title)", bundle: #bundle)
            }
            .toggleStyle(.checkbox)
            // The title beside it is not the checkbox's: a click there shows the parameters.
            .labelsHidden()
            VStack(alignment: .leading) {
                title
                if !details.isEmpty {
                    Text(verbatim: details.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let problem = editor.problem(at: index) {
                    // What the engine reported, e.g. a compile log, can run long: the tooltip shows it whole.
                    NodeProblemLabel(Text(problem.message))
                        .lineLimit(problem.detail == nil ? 3 : nil)
                        .help(Text(problem.message))
                    if let detail = problem.detail {
                        Text(verbatim: detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .help(Text(verbatim: detail))
                    }
                }
            }
            Spacer()
            HookTags(hooks: hooks)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A type no module offers shows by its id, not translated.
    private var title: Text {
        type.map { Text($0.title) } ?? Text(verbatim: editor.typeID(at: index))
    }

    /// Its file's, else those playback reports.
    private var hooks: [String] {
        tags.isEmpty ? editor.statistics(at: index)?.hooks ?? [] : tags
    }

    /// The module's name, not translated, unless the title says it, then what playback measured while the node is on.
    private var details: [String] {
        var details: [String] = []
        if let source = editor.module(at: index)?.name, type.map({ String(localized: $0.title) }) != source {
            details.append(source)
        }
        guard editor[isOn: index], let statistics = editor.statistics(at: index) else { return details }
        if let time = statistics.timePerFrame {
            details.append(String(localized: "\(PipelineHookRow.milliseconds(time)) ms per frame", bundle: #bundle))
        }
        if let time = statistics.gpuTimePerFrame {
            details.append(String(localized: "GPU \(PipelineHookRow.milliseconds(time)) ms per frame", bundle: #bundle))
        }
        if let rate = statistics.retimedFrameRate {
            let text = rate.formatted(.number.precision(.fractionLength(0...3)))
            details.append(String(localized: "Outputs \(text) fps", bundle: #bundle))
        }
        return details
    }
}
