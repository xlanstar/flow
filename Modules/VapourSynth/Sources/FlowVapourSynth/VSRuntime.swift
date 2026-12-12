public import FlowModuleAPI
import Synchronization

/// A VapourSynth script and the variables it reads besides `video_in`.
public struct VapourSynthScript: Sendable, Equatable {
    public enum Argument: Sendable, Equatable {
        case bool(Bool)
        case integer(Int)
        case number(Double)
        case string(String)
    }

    /// Python source that reads the clip `video_in` and calls `set_output()`.
    public var source: String
    /// Names the script in tracebacks and errors, e.g. the imported file's name.
    public var name: String
    public var arguments: [String: Argument]

    public init(source: String, name: String, arguments: [String: Argument] = [:]) {
        self.source = source
        self.name = name
        self.arguments = arguments
    }
}

/// A Frame Graph node `VSRuntime` runs (docs/architecture/modules.md#vapoursynth): its script, in a segment's graph
/// after the previous node's.
public protocol VapourSynthFilterNode: FilterNode {
    /// Read when the segment is made; constant.
    var script: VapourSynthScript { get }
}

extension VapourSynthFilterNode {
    public var runtime: RuntimeID { VSRuntime.runtimeID }
}

/// `vapoursynth.script`'s node: an imported script.
final class VapourSynthScriptNode: VapourSynthFilterNode {
    let script: VapourSynthScript
    let descriptor: NodeDescriptor

    init(script: VapourSynthScript, id: String = VapourSynthScriptType.typeID) {
        self.script = script
        descriptor = NodeDescriptor(id: id, placement: .frame)
    }

    func setQuality(_ level: Int) {}
}

/// Runs consecutive `VapourSynthFilterNode`s as one VapourSynth graph.
public final class VSRuntime: FrameRuntime {
    public static let runtimeID = RuntimeID("vapoursynth")

    public let id = VSRuntime.runtimeID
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
    public func requirements(for nodes: [any RenderNode]) -> SegmentRequirements {
        SegmentRequirements(pixelFormats: VapourSynthFormat.inputs, heldInputFrames: FrameExchange.maxInputWindow)
    }

    /// Evaluates the scripts, which may take hundreds of milliseconds (QTGMC). The first segment loads VapourSynth and
    /// starts Python, so a launch that runs no script pays neither.
    public func makeSegment(_ nodes: [any RenderNode], input: any FrameSource, maxHeldFrames: Int) throws -> any FrameSource {
        let scripts = try nodes.map { node throws(VapourSynthError) in
            guard let node = node as? any VapourSynthFilterNode else { throw .foreignNode(node.descriptor.id) }
            return node.script
        }
        let library = try VapourSynthLibrary.load(installation.withLock { $0 }.get())
        return try VapourSynthSegment(library: library, scripts: scripts, input: input, maxHeldFrames: maxHeldFrames)
    }
}
