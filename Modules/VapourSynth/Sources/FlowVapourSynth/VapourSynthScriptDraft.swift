/// An imported script open in the module tab's editor: its name and the source read when it was opened.
struct VapourSynthScriptDraft: Identifiable, Equatable {
    let name: String
    let source: String

    var id: String { name }
}
