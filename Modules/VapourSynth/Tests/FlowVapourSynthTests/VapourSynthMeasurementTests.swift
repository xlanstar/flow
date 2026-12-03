@testable import FlowVapourSynth
import CVapourSynth
import Darwin
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import MachO
import Testing

/// Costs and process-wide effects of VapourSynth, printed for the roadmap's known issues. Python has started by the time
/// a test runs (the suites' traits load it), so this reports its state, not the change:
/// `FLOW_VAPOURSYNTH_MEASURE=1 swift test -c release -Xswiftc -enable-testing --filter VapourSynthMeasurementTests`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["FLOW_VAPOURSYNTH_MEASURE"] != nil))
struct VapourSynthMeasurementTests {
    private let clock = ContinuousClock()

    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return Double(info.phys_footprint) / 1_048_576
    }

    private static func signalHandlers() -> String {
        [(SIGINT, "INT"), (SIGPIPE, "PIPE"), (SIGTERM, "TERM"), (SIGCHLD, "CHLD"), (SIGXFSZ, "XFSZ")].map { signal, name in
            var action = sigaction()
            sigaction(signal, nil, &action)
            let handler = unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
            return "\(name)=\(handler == 0 ? "default" : handler == 1 ? "ignore" : "custom")"
        }.joined(separator: " ")
    }

    private static func homebrewImages() -> [String] {
        (0..<_dyld_image_count()).compactMap { index in
            guard let name = _dyld_get_image_name(index).map({ String(cString: $0) }), name.hasPrefix("/opt/homebrew") else { return nil }
            return name
        }
    }

    @Test func processWideEffects() throws {
        let library = try installedVapourSynth.get()
        print("measure: footprint with Python \(Self.footprint()) MB")
        print("measure: LC_CTYPE \(String(cString: setlocale(LC_CTYPE, nil))), signals \(Self.signalHandlers())")
        print("measure: Homebrew images \(Self.homebrewImages())")
        var info = VSCoreInfo()
        let core = try #require(library.api.pointee.createCore(0))
        library.api.pointee.getCoreInfo(core, &info)
        print(
            "measure: \(String(cString: info.versionString).split(separator: "\n").first ?? ""), threads \(info.numThreads), cache \(info.maxFramebufferSize >> 20) MB"
        )
        library.api.pointee.freeCore(core)
    }

    @Test func evaluationAndFrameCosts() async throws {
        let library = try installedVapourSynth.get()
        let runtime = VSRuntime(installation: library.installation)
        let qosFile = FileManager.default.temporaryDirectory.appending(path: "vs-qos-\(UUID().uuidString)").path(percentEncoded: false)
        let scripts = [
            ("trivial", "video_in.set_output()"),
            ("BoxBlur ×8", "c = video_in\nfor _ in range(8):\n    c = c.std.BoxBlur(hradius=4, vradius=4)\nc.set_output()"),
            ("QoS probe", """
            import ctypes
            libc = ctypes.CDLL(None)
            def probe(n, f):
                with open(path, 'a') as out:
                    out.write(f'{libc.qos_class_self():#x}\\n')
                return f
            video_in.std.ModifyFrame(video_in, probe).set_output()
            """),
        ]
        for (name, source) in scripts {
            let input = try makeSource(.nv12, size: PixelSize(width: 1920, height: 1080), count: 60)
            let node = scriptNode(source, arguments: ["path": .string(qosFile)])
            let created = clock.now
            _ = library.api.pointee.createCore(0).map { library.api.pointee.freeCore($0) }
            let coreCost = clock.now - created
            let made = clock.now
            let segment = try runtime.makeSegment([node], input: input, maxHeldFrames: 4)
            let evaluation = clock.now - made
            var rebuilds: [Duration] = []
            for _ in 0..<5 {
                input.reset()
                segment.reset()
                let reset = clock.now
                _ = try await segment.next()
                rebuilds.append(clock.now - reset)
            }
            input.reset()
            segment.reset()
            _ = try await segment.next()
            let frames = clock.now
            var count = 1
            while try await segment.next() != nil {
                count += 1
            }
            let perFrame = (clock.now - frames) / (count - 1)
            print("measure: \(name): core \(coreCost), makeSegment \(evaluation), reset + first frame \(rebuilds), \(perFrame) per 1080p frame after")
        }
        let qos = Set((try? String(contentsOfFile: qosFile, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? [])
        print("measure: footprint after the graphs \(Self.footprint()) MB")
        print("measure: QoS of VapourSynth's filter threads \(qos) (0x21 user-interactive, 0x19 user-initiated, 0x15 default, 0x11 utility)")
        try? FileManager.default.removeItem(atPath: qosFile)
    }
}
