import FlowModuleAPI
import FlowPlayerAPI
import Foundation

/// "VapourSynth Script": one imported `.vpy` script as a Frame Graph node.
struct VapourSynthScriptType: NodeType {
    static let typeID = "vapoursynth.script"
    /// Its parameter: the imported script's name.
    static let scriptParameter = "script"

    let scripts: VapourSynthScripts

    var id: String { Self.typeID }
    var title: LocalizedStringResource { .vapourSynth("VapourSynth Script") }
    var runtime: RuntimeID { VSRuntime.runtimeID }

    var parameters: [NodeParameter] {
        let script = NodeParameter(
            name: Self.scriptParameter, title: .vapourSynth("Script"),
            kind: .file(extensions: [VapourSynthScripts.fileExtension]), defaultValue: .string("")
        )
        return [script]
    }

    /// The imported scripts, as last listed: called on the main actor at every component change, so it reads no disk.
    func files(for parameter: String) -> [String] {
        parameter == Self.scriptParameter ? scripts.names : []
    }

    /// Reads the script now: the node keeps that source until the entry changes.
    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        let name = String(propertyValue: arguments[Self.scriptParameter] ?? .string("")) ?? ""
        return try [VapourSynthFilterNode(script: scripts.script(named: name))]
    }
}
