import FlowModuleUI
import FlowPlayerAPI
import SwiftUI

/// The control of a node parameter, by its kind: a slider or field for a number, a switch, or a picker of choices or
/// files.
struct NodeParameterControl: View {
    @Bindable var editor: NodeListEditor
    let index: Int
    let parameter: NodeParameter
    let catalog: (any ModuleViewCatalog)?

    var body: some View {
        switch parameter.kind {
        case .number:
            NodeNumberControl(
                parameter: parameter, value: $editor[number: index, parameter: parameter.name], isAdjusted: isAdjusted, reset: reset
            )
        case .bool:
            Toggle(isOn: $editor[flag: index, parameter: parameter.name]) {
                Text(parameter.title)
            }
        case .choice:
            // Choices are values of the module's, not translated.
            AdjustmentRow(title: parameter.title, isAdjusted: isAdjusted, reset: reset) {
                Picker(selection: $editor[string: index, parameter: parameter.name]) {
                    ForEach(editor.options(index, parameter: parameter), id: \.self) { choice in
                        Text(verbatim: choice).tag(choice)
                    }
                } label: {
                    Text(parameter.title)
                }
            }
        case .file(let extensions):
            NodeFileParameterPicker(
                editor: editor, index: index, parameter: parameter, extensions: extensions,
                importer: catalog?.fileImporter(nodeType: editor.typeID(at: index), parameter: parameter.name)
            )
        }
    }

    private var isAdjusted: Bool {
        editor.isAdjusted(index, parameter: parameter.name)
    }

    private func reset() {
        editor.reset(index, parameter: parameter.name)
    }
}
