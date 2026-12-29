public import Foundation

/// The Flow.app that on-screen targets launch: the shipped app (docs/benchmark.md#principles).
public enum FlowApp {
    /// `FLOW_BENCH_APP`, else `scripts/build.sh` output; `nil` if missing.
    public static let url: URL? = {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path = ProcessInfo.processInfo.environment["FLOW_BENCH_APP"]
            ?? root.appending(path: "build/release/Flow.app").path(percentEncoded: false)
        return FileManager.default.fileExists(atPath: path) ? URL(filePath: path) : nil
    }()

    public static let missing = "Flow.app not found; run scripts/build.sh or set FLOW_BENCH_APP"

    /// `FLOW_BENCH_APP_ARGUMENTS`, split on spaces: extra launch arguments (user defaults) for an A/B of a switch.
    public static let arguments: [String] = (ProcessInfo.processInfo.environment["FLOW_BENCH_APP_ARGUMENTS"] ?? "")
        .split(separator: " ")
        .map(String.init)
}
