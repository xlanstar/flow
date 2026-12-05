import SwiftUI

/// Edits an imported script in a sheet: Save writes it over the file, Cancel leaves the file as it was. A failed save
/// keeps the sheet open with the text.
struct VapourSynthScriptEditor: View {
    let draft: VapourSynthScriptDraft
    let model: VapourSynthModel
    @State private var source: String
    @State private var saveError: VapourSynthError?
    @Environment(\.dismiss) private var dismiss

    init(draft: VapourSynthScriptDraft, model: VapourSynthModel) {
        self.draft = draft
        self.model = model
        _source = State(initialValue: draft.source)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: draft.name)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding()
            TextEditor(text: $source)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                .accessibilityLabel(Text("Script", bundle: #bundle))
                .frame(minWidth: 480, idealWidth: 640, minHeight: 240, idealHeight: 420)
            Text("A video already playing keeps the previous version until the node list changes or another video opens.", bundle: #bundle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding([.horizontal, .top])
            HStack {
                Spacer()
                Button(role: .cancel) {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: #bundle)
                }
                .keyboardShortcut(.cancelAction)
                // ⌘S: Return types a newline in the editor.
                Button(action: save) {
                    Text("Save", bundle: #bundle)
                }
                .keyboardShortcut("s")
                .disabled(source == draft.source)
            }
            .padding()
        }
        .alert(.vapourSynth("Can’t Save “\(draft.name)”"), item: $saveError) { _ in
        } message: { error in
            Text(verbatim: error.description)
        }
    }

    private func save() {
        do {
            try model.saveScript(source, to: draft.name)
            dismiss()
        } catch {
            saveError = error
        }
    }
}
