/// Why a `vapoursynth.svp` entry makes no node; the description is shown with the node and logged.
enum SVPError: Error, Equatable, CustomStringConvertible {
    /// The entry's `script` parameter names no script.
    case noScript
    /// An entry names a script SVP Manager did not add in this launch.
    case scriptNotAdded(String)
    /// The script cannot be read, with the file system's reason.
    case scriptFile(name: String, reason: String)

    var description: String {
        switch self {
        case .noScript: "no script is selected"
        case .scriptNotAdded(let name): "SVP Manager has not added \(name)"
        case .scriptFile(let name, let reason): "\(name): \(reason)"
        }
    }
}
