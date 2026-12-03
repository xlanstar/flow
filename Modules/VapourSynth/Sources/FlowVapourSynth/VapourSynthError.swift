/// Why a VapourSynth segment could not be made or stopped; the description is shown with the node and logged.
enum VapourSynthError: Error, Sendable, Equatable, CustomStringConvertible {
    /// A node of another runtime was given to `VSRuntime`.
    case foreignNode(String)
    /// The script raised a Python exception or failed to evaluate; VSScript's message, with the traceback.
    case script(name: String, message: String)
    /// VapourSynth cannot take the input, e.g. a size that is not a multiple of the chroma subsampling.
    case unsupportedInput(String)
    /// The script did not call `set_output()`.
    case noOutput(name: String)
    /// The script's output cannot be shown, e.g. variable size or format, or audio.
    case unsupportedOutput(String)
    /// The output's frame rate is variable (0); the core shows the input instead.
    case variableFrameRate
    /// A VapourSynth call failed, e.g. creating a filter or converting the output format.
    case call(String)
    /// Getting an output frame failed: a filter's error.
    case frame(Int, String)
    /// The input changed layout or size within the stream.
    case inputChanged(String)
    /// The rebuilt graph's output differs from the first one, e.g. a script that depends on more than its input.
    case outputChanged
    /// The node's `script` parameter names no script.
    case noScript
    /// No imported script has the name, e.g. it was removed.
    case scriptNotImported(String)
    /// An imported script that cannot be read or written, with the file system's reason.
    case scriptFile(name: String, reason: String)
    /// Only `.vpy` files are imported.
    case notAScript(String)
    /// The host keeps no module files (Benchmarks), so there are no imported scripts.
    case noStorage
    /// An SVP entry names a script SVP Manager did not add in this launch.
    case svpScriptNotAdded(String)

    var description: String {
        switch self {
        case .foreignNode(let node): "\(node) is not a VapourSynth node"
        case .script(let name, let message): "\(name): \(message)"
        case .unsupportedInput(let reason): "unsupported input: \(reason)"
        case .noOutput(let name): "\(name) sets no output; call set_output()"
        case .unsupportedOutput(let reason): "unsupported output: \(reason)"
        case .variableFrameRate: "the output has a variable frame rate"
        case .call(let message): message
        case .frame(let index, let message): "frame \(index): \(message)"
        case .inputChanged(let reason): "the input changed: \(reason)"
        case .outputChanged: "the script's output changed after a reset"
        case .noScript: "no script is selected"
        case .scriptNotImported(let name): "\(name) is not imported"
        case .scriptFile(let name, let reason): "\(name): \(reason)"
        case .notAScript(let name): "\(name) is not a .vpy script"
        case .noStorage: "this player keeps no imported scripts"
        case .svpScriptNotAdded(let name): "SVP Manager has not added \(name)"
        }
    }
}
