import Darwin
public import Foundation
public import MetricKit

/// MetricKit's reports of crashes in past runs, which it hands over once each, at some point after `start()`
/// (docs/architecture/modules.md#recovery).
public final class CrashReports: NSObject, MXMetricManagerSubscriber, Sendable {
    private let received: @Sendable (_ callStackTrees: [Data]) -> Void

    /// - Parameter received: On a background thread, each crash's `MXCallStackTree.jsonRepresentation()`.
    public init(received: @escaping @Sendable (_ callStackTrees: [Data]) -> Void) {
        self.received = received
    }

    /// Serial, so `stop()` removes the subscriber after `start()` added it.
    private let queue = DispatchQueue(label: "dev.lanstar.flow.crash-reports", qos: .utility)

    /// Subscribes on a background thread: MetricKit's first call takes a few milliseconds, too long for launch.
    public func start() {
        queue.async { MXMetricManager.shared.add(self) }
    }

    public func stop() {
        queue.async { MXMetricManager.shared.remove(self) }
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let trees = payloads.flatMap { $0.crashDiagnostics ?? [] }.map { $0.callStackTree.jsonRepresentation() }
        if !trees.isEmpty { received(trees) }
    }
}

/// The crashed thread in `MXCallStackTree.jsonRepresentation()` of a crash: one stack per thread, the one with
/// `threadAttributed` crashed, each frame's caller its only `subFrames`.
enum CrashedThread {
    /// How many frames from the top count as the crash's: room above the module's own frame for `abort()`, an assertion,
    /// or a C++ terminate handler.
    static let topFrames = 10

    /// The name of the image Flow's code is in, as `binaryName` gives it: the executable, or `Flow.debug.dylib` in a
    /// debug build.
    static let flowImage: String? = {
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let path = info.dli_fname else { return nil }
        return URL(filePath: String(cString: path)).lastPathComponent
    }()

    /// The image UUIDs of the crashed thread's top `topFrames` frames, the top first, up to the first frame in
    /// `executable` (by `binaryName`, as `flowImage`): a module that called into Flow did not crash it. Empty if the JSON does not
    /// read.
    static func topImages(in callStackTree: Data, above executable: String?) -> [UUID] {
        guard let tree = try? JSONSerialization.jsonObject(with: callStackTree) as? [String: Any],
              let stacks = tree["callStacks"] as? [[String: Any]],
              let crashed = stacks.first(where: { $0["threadAttributed"] as? Bool == true })
        else { return [] }
        var images: [UUID] = []
        var frame = (crashed["callStackRootFrames"] as? [[String: Any]])?.first
        for _ in 0..<topFrames {
            guard let current = frame else { break }
            if let executable, current["binaryName"] as? String == executable { break }
            if let uuid = (current["binaryUUID"] as? String).flatMap(UUID.init(uuidString:)) { images.append(uuid) }
            frame = (current["subFrames"] as? [[String: Any]])?.first
        }
        return images
    }
}
