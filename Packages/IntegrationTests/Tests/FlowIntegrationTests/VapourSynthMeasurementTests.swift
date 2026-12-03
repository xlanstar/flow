@testable import FlowVapourSynth
import Darwin
import FlowController
import FlowEngine
import FlowMedia
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// End-to-end costs of VapourSynth scripts against no nodes, printed for the roadmap's known issues: seek latency (the
/// graph is evaluated again on every seek), each frame's time in the segment (copies in and out included), and the
/// process footprint, which runs in one process and so carries over. Release build, on a quiet machine:
/// `FLOW_VAPOURSYNTH_MEASURE=1 swift test -c release -Xswiftc -enable-testing --package-path Packages/IntegrationTests --filter VapourSynthMeasurementTests`.
@MainActor
@Suite(
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["FLOW_VAPOURSYNTH_MEASURE"] != nil),
    .enabled(if: vapourSynthMissing == nil, Comment(rawValue: vapourSynthMissing ?? ""))
)
final class VapourSynthMeasurementTests {
    static let scripts = [
        "copy.vpy": "video_in.set_output()",
        "blur.vpy": "video_in.std.BoxBlur(hradius=2, vradius=2).set_output()",
        // Two frames before and after each: a temporal filter's input window.
        "temporal.vpy": "video_in.std.AverageFrames(weights=[1] * 5).set_output()",
    ]
    static let seekTargets = [12.0, 3.0, 17.5, 8.25, 14.0, 6.5, 10.75, 4.5]

    let storage = FileManager.default.temporaryDirectory.appending(path: "FlowVapourSynthMeasure-\(UUID())", directoryHint: .isDirectory)
    private let clock = ContinuousClock()

    init() throws {
        let folder = storage.appending(path: VapourSynthModule.id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, source) in Self.scripts {
            try Data(source.utf8).write(to: folder.appending(path: name))
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: storage)
    }

    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return Double(info.phys_footprint) / 1_048_576
    }

    /// Polls every millisecond, for latencies.
    private func wait(timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let deadline = clock.now + timeout
        while !condition() {
            guard clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return true
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    }

    @Test(arguments: ["bench-1080p24-h264.mp4", "bench-2160p60-hevc10-hdr10.mp4"])
    func seekFrameAndMemoryCosts(_ fixture: String) async throws {
        for scripts in [[], ["copy.vpy"], ["blur.vpy"], ["temporal.vpy"]] {
            let harness = Harness(modules: [ModuleEntry(VapourSynthModule.self)], moduleStorage: storage)
            try #require(await harness.wait {
                harness.player.value(of: .renderNodeTypes).contains { $0.id == VapourSynthScriptType.typeID && $0.files["script"]?.isEmpty == false }
            })
            try harness.player.set(.renderFrameNodes, to: scripts.map { ["type": .string(VapourSynthScriptType.typeID), "script": .string($0)] })
            let before = Self.footprint()
            let loading = clock.now
            try await harness.load(fixture)
            try #require(await wait { harness.runtime.renders.count.load(ordering: .relaxed) > 0 })
            let firstFrame = Self.milliseconds(clock.now - loading)
            try #require(await wait { harness.position > 1 })

            // Each frame's time in the segment over 3 s of playback.
            let start = harness.player.statistics.frameSegments.first
            try #require(await wait { harness.position > 4 })
            let end = harness.player.statistics.frameSegments.first
            let frames = Double((end?.outputFrames ?? 0) - (start?.outputFrames ?? 0))
            let perFrame = frames > 0 ? Double((end?.time ?? 0) - (start?.time ?? 0)) / frames / 1e6 : 0
            let playing = Self.footprint()

            var exact: [Double] = []
            var keyframe: [Double] = []
            for (index, target) in Self.seekTargets.enumerated() {
                let generation = harness.runtime.renders.lastGeneration.load(ordering: .relaxed)
                let mode: SeekMode = index.isMultiple(of: 2) ? .exact : .keyframe
                let seek = clock.now
                try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: target), mode: mode))
                try #require(await wait { harness.runtime.renders.lastGeneration.load(ordering: .relaxed) > generation })
                let latency = Self.milliseconds(clock.now - seek)
                if mode == .exact { exact.append(latency) } else { keyframe.append(latency) }
                try await Task.sleep(for: .milliseconds(300))
            }
            let statistics = harness.player.statistics
            await harness.session.shutdown()
            let after = Self.footprint()
            let name = scripts.first ?? "no nodes"
            print(
                "measure: \(fixture) \(name): first frame \(Int(firstFrame)) ms, seek exact median \(Int(Self.median(exact))) ms \(exact.map(Int.init)), keyframe median \(Int(Self.median(keyframe))) ms \(keyframe.map(Int.init)), segment \(String(format: "%.2f", perFrame)) ms/frame, footprint \(Int(before)) → \(Int(playing)) MB playing, \(Int(after)) MB after, dropped \(statistics.playback.framesDropped), bypass \(statistics.frameSegments.first?.bypassReason ?? "none")"
            )
        }
    }
}
