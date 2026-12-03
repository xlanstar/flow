import SwiftUI

/// A Display Graph hook in the Pipeline section: its nodes in the order they run, each with its pass and GPU time, or why
/// it is left out; a bypassed node or a user shader left out is marked as a problem, a module's node left out, e.g. a
/// scaler `render.scale` did not pick, is not.
struct PipelineHookRow: View {
    let hook: ProcessingPipeline.HookNodes
    let passCount: Int

    /// `time` in milliseconds to a tenth, in the app's number format.
    static func milliseconds(_ time: Duration) -> String {
        (time / .milliseconds(1)).formatted(.number.precision(.fractionLength(1)))
    }

    var body: some View {
        VStack(alignment: .leading) {
            // mpv's hook names, not translated.
            Text(verbatim: hook.hook)
            ForEach(hook.nodes.indices, id: \.self) { index in
                node(hook.nodes[index])
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func node(_ node: ProcessingPipeline.DisplayNode) -> some View {
        if let pass = node.pass {
            Text("\(node.id) · pass \(pass + 1) of \(passCount)", bundle: #bundle)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let time = node.gpuTimePerFrame {
                let milliseconds = Self.milliseconds(time)
                Group {
                    if node.sharesPass {
                        Text("GPU \(milliseconds) ms per frame, with the built-in steps of its pass", bundle: #bundle)
                    } else {
                        Text("GPU \(milliseconds) ms per frame", bundle: #bundle)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        } else if let reason = node.bypassReason {
            NodeProblemLabel(Text("\(node.id) · bypassed: \(reason)", bundle: #bundle))
        } else {
            let text = Text("\(node.id) · skipped: \(node.skippedReason ?? "")", bundle: #bundle)
            if node.isUserShader {
                NodeProblemLabel(text)
            } else {
                Label {
                    text
                } icon: {
                    Image(systemName: "minus.circle")
                        .accessibilityHidden(true)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}
