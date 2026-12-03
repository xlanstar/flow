import FlowPlayerAPI
import SwiftUI

/// A user shader's `//!PARAM`: a slider or field for a number, a picker for an `ENUM`; notes the other shaders it sets
/// too.
struct UserShaderParameterControl: View {
    @Bindable var editor: UserShaderEditor
    /// The shader's name.
    let shader: String
    let parameter: NodeParameter

    var body: some View {
        VStack(alignment: .leading) {
            switch parameter.kind {
            case .number:
                NodeNumberControl(
                    parameter: parameter, value: $editor[number: shader, parameter: parameter.name], isAdjusted: isAdjusted, reset: reset
                )
            case .choice(let choices):
                LabeledContent {
                    HStack {
                        // Choices are the shader's names, not translated.
                        Picker(selection: $editor[choice: shader, parameter: parameter.name]) {
                            ForEach(choices, id: \.self) { choice in
                                Text(verbatim: choice).tag(choice)
                            }
                        } label: {
                            Text(parameter.title)
                        }
                        .labelsHidden()
                        AdjustmentResetButton(title: parameter.title, isAdjusted: isAdjusted, action: reset)
                    }
                } label: {
                    Text(parameter.title)
                }
            case .bool, .file:
                // A //!PARAM is a number or an ENUM.
                EmptyView()
            }
            let others = editor.otherShaders(sharing: parameter.name, with: shader)
            if !others.isEmpty {
                Text("Also sets \(others.formatted(.list(type: .and)))", bundle: #bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var isAdjusted: Bool {
        editor.isAdjusted(shader, parameter: parameter)
    }

    private func reset() {
        editor.reset(parameter)
    }
}
