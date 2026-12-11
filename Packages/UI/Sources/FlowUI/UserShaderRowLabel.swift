import FlowModuleUI
import SwiftUI

/// A user shader's checkbox, titled by its file name, its hooks as tags at the trailing edge, its GPU time, and why it
/// is left out or bypassed. As wide as the row, so every row and its highlight reach the list's edge.
struct UserShaderRowLabel: View {
    @Bindable var editor: UserShaderEditor
    let row: UserShaderEditor.Row

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                // File names are not translated.
                Toggle(isOn: $editor[isChecked: row.type]) {
                    Text(verbatim: row.name)
                }
                .toggleStyle(.checkbox)
                Spacer()
                if let tags = row.file?.tags, !tags.isEmpty {
                    HStack {
                        // mpv's hook names, not translated.
                        ForEach(tags, id: \.self) { tag in
                            Text(verbatim: tag)
                                .font(.caption.monospaced())
                                .padding(.horizontal, 4)
                                .background(.quaternary, in: .capsule)
                        }
                    }
                    .fixedSize()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Hooks: \(tags.formatted(.list(type: .and)))", bundle: #bundle))
                }
            }
            if row.isChecked, let time = editor.statistics(of: row.type)?.gpuTimePerFrame {
                Text(.flowUI("GPU \(PipelineHookRow.milliseconds(time)) ms per frame"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            let problems = problems
            ForEach(problems.indices, id: \.self) { index in
                // A compile log can run long: the tooltip shows it whole.
                NodeProblemLabel(Text(problems[index]))
                    .lineLimit(3)
                    .help(Text(problems[index]))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Why a checked shader is left out: not imported, no nodes made, e.g. it does not compile, or skipped at a hook of
    /// this video.
    private var problems: [LocalizedStringResource] {
        guard row.isChecked else { return [] }
        var problems: [LocalizedStringResource] = []
        let statistics = editor.statistics(of: row.type)
        if let reason = statistics?.skipReason, row.file != nil {
            problems.append(.flowUI("Skipped: \(reason)"))
        } else if row.file == nil {
            problems.append(.flowUI("Not imported"))
        }
        if let reason = statistics?.bypassReason { problems.append(.flowUI("Bypassed: \(reason)")) }
        for skip in statistics?.skippedHooks ?? [] {
            problems.append(.flowUI("Skipped at \(skip.hook): \(skip.reason)"))
        }
        return problems
    }
}
