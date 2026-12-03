import FlowModuleAPI
import Synchronization

/// A VapourSynth script and the variables it reads besides `video_in`.
struct VapourSynthScript: Sendable, Equatable {
    enum Argument: Sendable, Equatable {
        case bool(Bool)
        case integer(Int)
        case number(Double)
        case string(String)
    }

    /// Python source that reads the clip `video_in` and calls `set_output()`.
    var source: String
    /// Names the script in tracebacks and errors, e.g. the imported file's name.
    var name: String
    var arguments: [String: Argument]

    init(source: String, name: String, arguments: [String: Argument] = [:]) {
        self.source = source
        self.name = name
        self.arguments = arguments
    }
}

/// A Frame Graph node `VSRuntime` runs: its script, in a segment's graph after the previous node's.
final class VapourSynthFilterNode: FilterNode {
    let script: VapourSynthScript
    let descriptor: NodeDescriptor
    let runtime = VSRuntime.runtimeID

    init(script: VapourSynthScript, id: String = VapourSynthScriptType.typeID) {
        self.script = script
        descriptor = NodeDescriptor(id: id, placement: .frame)
    }

    func setQuality(_ level: Int) {}
}

/// Runs consecutive `VapourSynthFilterNode`s as one VapourSynth graph.
final class VSRuntime: FrameRuntime {
    static let runtimeID = RuntimeID("vapoursynth")

    let id = VSRuntime.runtimeID
    /// The install the last search found, or why it found none; the module updates it when `vapoursynth.path` changes.
    private let installation: Mutex<Result<VapourSynthInstallation, VapourSynthUnavailable>>

    init(installation: VapourSynthInstallation) {
        self.installation = Mutex(.success(installation))
    }

    func update(_ installation: Result<VapourSynthInstallation, VapourSynthUnavailable>) {
        self.installation.withLock { $0 = installation }
    }

    /// Any decoder layout the segment copies into VapourSynth's frames. Its inputs run ahead of its outputs by up to
    /// the exchange's largest window: requests ahead, temporal filters, and decimation pull them before the output is
    /// out.
    func requirements(for nodes: [any RenderNode]) -> SegmentRequirements {
        SegmentRequirements(pixelFormats: VapourSynthFormat.inputs, heldInputFrames: FrameExchange.maxInputWindow)
    }

    /// Evaluates the scripts, which may take hundreds of milliseconds (QTGMC). The first segment loads VapourSynth and
    /// starts Python, so a launch that runs no script pays neither.
    func makeSegment(_ nodes: [any RenderNode], input: any FrameSource, maxHeldFrames: Int) throws -> any FrameSource {
        let scripts = try nodes.map { node throws(VapourSynthError) in
            guard let node = node as? VapourSynthFilterNode else { throw .foreignNode(node.descriptor.id) }
            return node.script
        }
        let library = try VapourSynthLibrary.load(installation.withLock { $0 }.get())
        return try VapourSynthSegment(library: library, scripts: scripts, input: input, maxHeldFrames: maxHeldFrames)
    }
}
