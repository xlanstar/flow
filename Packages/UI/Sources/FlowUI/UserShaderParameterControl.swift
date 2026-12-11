import FlowPlayerAPI
import SwiftUI

/// A user shader's `//!PARAM`: a slider or field for a number, a picker for an `ENUM`.
struct UserShaderParameterControl: View {
    @Bindable var editor: UserShaderEditor
    /// The shader's node type.
    let type: String
    let parameter: NodeParameter

    var body: some View {
        VStack(alignment: .leading) {
            switch parameter.kind {
            case .number:
                NodeNumberControl(
                    parameter: parameter, value: $editor[number: type, parameter: parameter.name], isAdjusted: isAdjusted, reset: reset
                )
            case .choice(let choices):
                LabeledContent {
                    HStack {
                        // Choices are the shader's names, not translated.
                        Picker(selection: $editor[choice: type, parameter: parameter.name]) {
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
        }
    }

    private var isAdjusted: Bool {
        editor.isAdjusted(type, parameter: parameter)
    }

    private func reset() {
        editor.reset(type, parameter: parameter)
    }
}
