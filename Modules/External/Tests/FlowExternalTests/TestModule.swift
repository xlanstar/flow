@testable import FlowExternal
import CoreVideo
import Darwin
import FlowMedia
import FlowModuleAPI
import FlowModuleFormat
import Foundation
import ObjectiveC
import OSLog
import Synchronization

/// A `.flowmodule` bundle in a temporary directory, built from `TestModules/` as authors' tools do and signed ad hoc;
/// removed with the fixture. Each fixture is its own image, so its counters start at 0.
final class TestModule {
    static let manifest: [String: any Sendable] = ["id": "com.example.synthetic", "name": "Synthetic", "version": "1.0.0", "abi": 0]
    static let sdkManifest: [String: any Sendable] = ["id": "com.example.sdk", "name": "SDK", "version": "1.0.0", "abi": 0]
    static let rustManifest: [String: any Sendable] = ["id": "com.example.rust", "name": "Rust", "version": "1.0.0", "abi": 0]
    static let sources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../TestModules").standardizedFileURL
    static let allocationCounter = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../Sources/AllocationCounter/AllocationCounter.c").standardizedFileURL
    static let moduleSDK = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../Packages/ModuleSDK").standardizedFileURL
    static let include = moduleSDK.appending(path: "Sources/FlowModuleABI/include")
    static let metalShaders = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../Metal/Shaders").standardizedFileURL
    /// `flow-module init`'s templates.
    static let templates = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../SDK").standardizedFileURL

    let root: URL
    let bundle: ModuleBundle

    /// SyntheticModule.c with `defines` (`TEST_*`), or `source` instead, and AllocationCounter.c, built with clang once
    /// per process for each and written into each fixture; checked as an installed module is, if `validated`. With
    /// `TEST_NODE`, also SyntheticNode.m, and `invertLibrary` as Contents/Resources/Invert.metallib.
    convenience init(
        defines: [String] = [],
        source: String? = nil,
        manifest: [String: any Sendable] = TestModule.manifest,
        validated: Bool = true
    ) async throws {
        let binary = try await Self.cBinary(CModule(defines: defines, source: source))
        let library = defines.contains("TEST_NODE") ? try await Self.invertLibrary.value : nil
        try await self.init(manifest: manifest, validated: validated) { root, output in
            try binary.write(to: output)
            if let library { try Self.writeResources(library, in: root) }
        }
    }

    /// SDKModule.swift, SDKNodes.swift, and HostLayoutProbe.swift with FlowModuleSDK linked statically, and
    /// AllocationCounter.c, built once per process and written into each fixture with Contents/Resources/Invert.metallib.
    static func sdk(manifest: [String: any Sendable] = TestModule.sdkManifest) async throws -> TestModule {
        let binary = try await sdkBinary.value
        let library = try await invertLibrary.value
        return try await TestModule(manifest: manifest, validated: true) { root, output in
            try binary.write(to: output)
            try writeResources(library, in: root)
        }
    }

    private static func writeResources(_ library: Data, in root: URL) throws {
        let resources = root.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try library.write(to: resources.appending(path: "Invert.metallib"))
    }

    /// SDK/rust/example, the Rust SDK's example, built by cargo once per process and written into each fixture with
    /// Contents/Resources/Invert.metallib; needs cargo in PATH.
    static func rust(manifest: [String: any Sendable] = TestModule.rustManifest) async throws -> TestModule {
        let binary = try await rustBinary.value
        let library = try await invertLibrary.value
        return try await TestModule(manifest: manifest, validated: true) { root, output in
            try binary.write(to: output)
            try writeResources(library, in: root)
        }
    }

    /// SDK/swift-template's module with FlowModuleSDK linked statically, built once per process.
    static func swiftTemplate(manifest: [String: any Sendable]) async throws -> TestModule {
        let binary = try await swiftTemplateBinary.value
        return try await TestModule(manifest: manifest, validated: true) { _, output in try binary.write(to: output) }
    }

    /// SDK/swift-template's module and HostLayoutProbe.swift, built once per process with FlowModuleSDK against a header
    /// whose FlowHost grew by `revisedHostGrowth` bytes and took the next tag, as a later header revision would.
    static func revisedHostTemplate() async throws -> TestModule {
        let binary = try await revisedHostTemplateBinary.value
        let manifest = ["id": "com.example.revised", "name": "Revised", "version": "1.0.0", "abi": 0] as [String: any Sendable]
        return try await TestModule(manifest: manifest, validated: true) { _, output in try binary.write(to: output) }
    }

    static let revisedHostGrowth = 32

    private init(manifest: [String: any Sendable], validated: Bool, build: (_ root: URL, _ output: URL) async throws -> Void) async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flowmodule", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: manifest).write(to: root.appending(path: "Contents/flowmodule.json"))
        let binary = root.appending(path: "Contents/MacOS/Module.dylib")
        try await build(root, binary)
        Self.checkCode(of: binary)
        bundle = try ModuleBundle(at: root)
        if validated { try bundle.validate(for: HostSupport(abiMajors: 0...0, capabilities: NativeHost.capabilities)) }
    }

    /// Has the system check the new binary, as it does the first time a file is mapped executable (20 ms or more), here off
    /// the main actor rather than in activate's dlopen, which every main-actor test would wait for. The mapping itself
    /// fails: dyld registers the signature first.
    private static func checkCode(of binary: URL) {
        let file = open(binary.path, O_RDONLY)
        guard file >= 0 else { return }
        defer { close(file) }
        let length = Int(getpagesize())
        let mapping = mmap(nil, length, PROT_READ | PROT_EXEC, MAP_PRIVATE, file, 0)
        if mapping != MAP_FAILED { munmap(mapping, length) }
    }

    /// Each with FlowModuleSDK aliased after its manifest's id, as `flow-module init` writes it.
    private static let sdkBinary = Task {
        try await buildSDKModule(
            ["SDKModule.swift", "SDKNodes.swift", "HostLayoutProbe.swift"].map { sources.appending(path: $0) },
            named: "SDKModule",
            sdk: "FlowModuleSDK_com_example_sdk"
        )
    }

    private static let swiftTemplateBinary = Task {
        try await buildSDKModule(
            [templates.appending(path: "swift-template/Sources/MyModule/MyModule.swift")],
            named: "MyModule",
            sdk: "FlowModuleSDK_com_example_mymodule"
        )
    }

    private static let revisedHostTemplateBinary = Task {
        let directory = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-revised-include", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.copyItem(at: include, to: directory)
        let header = directory.appending(path: "flow_module.h")
        var text = try String(contentsOf: header, encoding: .utf8)
        guard let tag = text.firstMatch(of: /typedef struct FlowHost_r([0-9]+) \{/), let revision = Int(tag.output.1),
              text.contains("\n} FlowHost;") else {
            throw TestModuleError(message: "flow_module.h: no FlowHost_r<N>")
        }
        text = text.replacing(tag.output.0, with: "typedef struct FlowHost_r\(revision + 1) {")
            .replacing("\n} FlowHost;", with: "\n    uint8_t revised[\(revisedHostGrowth)];\n} FlowHost;")
        try text.write(to: header, atomically: true, encoding: .utf8)
        return try await buildSDKModule(
            [templates.appending(path: "swift-template/Sources/MyModule/MyModule.swift"), sources.appending(path: "HostLayoutProbe.swift")],
            named: "MyModule",
            sdk: "FlowModuleSDK_com_example_revised",
            include: directory
        )
    }

    /// In SDK/rust/target, which later runs reuse; signed in a temporary copy.
    private static let rustBinary = Task {
        let workspace = templates.appending(path: "rust", directoryHint: .isDirectory)
        let target = workspace.appending(path: "target", directoryHint: .isDirectory)
        try await run(URL(filePath: "/usr/bin/env"), [
            "cargo", "build", "--release", "--locked", "--manifest-path", workspace.appending(path: "Cargo.toml").path,
            "--target-dir", target.path, "-p", "flow-module-example",
        ])
        let built = target.appending(path: "release/libflow_module_example.dylib")
        let directory = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-rust-module", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appending(path: "Module.dylib")
        try FileManager.default.copyItem(at: built, to: output)
        try await run("codesign", ["--force", "--sign", "-", output.path])
        return try Data(contentsOf: output)
    }

    /// FlowMetal's Invert.metal and Blend.metal, and InvertSample.metal, compiled as an author would.
    private static let invertLibrary = Task {
        let directory = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-metal", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appending(path: "Invert.metallib")
        try await run("metal", [
            "-std=metal4.0", "-o", output.path, metalShaders.appending(path: "Invert.metal").path,
            metalShaders.appending(path: "Blend.metal").path, sources.appending(path: "InvertSample.metal").path,
        ])
        return try Data(contentsOf: output)
    }

    /// What a C fixture is built from.
    private struct CModule: Hashable {
        var defines: [String]
        var source: String?
    }

    /// Each C module's build, shared by its fixtures: dozens of tests running clang at once take minutes on few cores.
    private static let cBinaries = Mutex<[CModule: Task<Data, any Error>]>([:])

    private static func cBinary(_ module: CModule) async throws -> Data {
        let build = cBinaries.withLock { builds in
            if let build = builds[module] { return build }
            let build = Task { try await buildCModule(module) }
            builds[module] = build
            return build
        }
        return try await build.value
    }

    /// The signed binary of `module`, its build directory removed.
    private static func buildCModule(_ module: CModule) async throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-c-module", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var input = sources.appending(path: "SyntheticModule.c")
        if let source = module.source {
            input = directory.appending(path: "Module.c")
            try source.write(to: input, atomically: true, encoding: .utf8)
        }
        let output = directory.appending(path: "Module.dylib")
        let nodes = module.defines.contains("TEST_NODE")
            ? ["-fobjc-arc", "-framework", "Foundation", "-framework", "Metal", sources.appending(path: "SyntheticNode.m").path]
            : []
        try await run("clang", [
            "-dynamiclib", "-arch", "arm64", "-mmacosx-version-min=26.0", "-std=c11", "-Wall", "-Wextra", "-Werror",
            "-install_name", "@rpath/Module.dylib", "-I", include.path, "-framework", "CoreVideo", "-framework", "CoreFoundation",
        ] + module.defines.map { "-D\($0)" } + ["-o", output.path, input.path, allocationCounter.path] + nodes)
        try await run("codesign", ["--force", "--sign", "-", output.path])
        return try Data(contentsOf: output)
    }

    private static let swiftFlags = [
        "-target", "arm64-apple-macos26.0", "-swift-version", "6", "-parse-as-library",
        "-enable-upcoming-feature", "MemberImportVisibility", "-enable-upcoming-feature", "ExistentialAny",
        "-enable-upcoming-feature", "InternalImportsByDefault",
    ]

    /// The module `named` of `moduleSources` with FlowModuleSDK as `sdk`, as SwiftPM builds a `moduleAliases` dependency,
    /// FlowModuleABI from `include`, and AllocationCounter.c; the signed binary, its build directory removed. The SDK is
    /// compiled into a static library as SwiftPM does in debug: a frontend per core rather than one for the whole module.
    private static func buildSDKModule(_ moduleSources: [URL], named name: String, sdk: String, include: URL = include) async throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-sdk-module", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sdkSources = try FileManager.default.contentsOfDirectory(at: moduleSDK.appending(path: "Sources/FlowModuleSDK"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .map(\.path)
        let counter = directory.appending(path: "AllocationCounter.o")
        let flags = swiftFlags + ["-I", include.path]
        async let library: Void = run("swiftc", flags + [
            "-module-name", sdk, "-package-name", "ModuleSDK", "-j", "\(ProcessInfo.processInfo.activeProcessorCount)",
            "-emit-module", "-emit-module-path", directory.appending(path: "\(sdk).swiftmodule").path,
            "-emit-library", "-static", "-o", directory.appending(path: "lib\(sdk).a").path,
        ] + sdkSources)
        async let counted: Void = run("clang", ["-c", "-arch", "arm64", "-mmacosx-version-min=26.0", "-o", counter.path, allocationCounter.path])
        _ = try await (library, counted)
        let output = directory.appending(path: "Module.dylib")
        try await run("swiftc", flags + [
            "-module-name", name, "-module-alias", "FlowModuleSDK=\(sdk)", "-emit-library", "-I", directory.path, "-L", directory.path, "-l\(sdk)",
            "-Xlinker", "-install_name", "-Xlinker", "@rpath/Module.dylib", "-o", output.path,
        ] + moduleSources.map(\.path) + [counter.path])
        try await run("codesign", ["--force", "--sign", "-", output.path])
        return try Data(contentsOf: output)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    /// Whether the binary is loaded, without loading it.
    var isLoaded: Bool {
        guard let handle = dlopen(bundle.binary.path, RTLD_NOLOAD) else { return false }
        dlclose(handle)
        return true
    }

    /// The names of the loaded image's ObjC classes, which the runtime warns of when another image has one too.
    var classNames: Set<String> {
        guard let handle = dlopen(bundle.binary.path, RTLD_NOLOAD) else { preconditionFailure("not loaded") }
        defer { dlclose(handle) }
        var info = Dl_info()
        guard let entry = dlsym(handle, "flow_module_v0"), dladdr(entry, &info) != 0, let image = info.dli_fname else {
            preconditionFailure("no image of flow_module_v0")
        }
        var count: UInt32 = 0
        guard let names = objc_copyClassNamesForImage(image, &count) else { return [] }
        defer { free(names) }
        return Set((0..<Int(count)).map { String(cString: names[$0]) })
    }

    /// `flow_test_counter(name)` of the loaded image.
    func counter(_ name: String) -> Int64 {
        symbol("flow_test_counter", as: (@convention(c) (UnsafePointer<CChar>) -> Int64).self)(name)
    }

    /// `flow_test_text(name)` of the loaded image.
    func text(_ name: String) -> String {
        String(cString: symbol("flow_test_text", as: (@convention(c) (UnsafePointer<CChar>) -> UnsafePointer<CChar>).self)(name))
    }

    /// Heap allocations on this thread while `body` runs; `nil` if another malloc logger is installed.
    func allocations(_ body: () throws -> Void) rethrows -> UInt64? {
        let start = symbol("flow_test_allocations_start", as: (@convention(c) () -> Int32).self)
        let stop = symbol("flow_test_allocations_stop", as: (@convention(c) () -> UInt64).self)
        guard start() == 0 else { return nil }
        defer { _ = stop() }
        try body()
        return stop()
    }

    /// `flow_test_host_size(generic)` of the loaded image: HostLayoutProbe.swift's.
    func hostSize(generic: Bool) -> Int {
        symbol("flow_test_host_size", as: (@convention(c) (Bool) -> Int).self)(generic)
    }

    /// `flow_test_host_copy_keeps_the_next_bytes()` of the loaded image: HostLayoutProbe.swift's.
    var hostCopyKeepsTheNextBytes: Bool {
        symbol("flow_test_host_copy_keeps_the_next_bytes", as: (@convention(c) () -> Bool).self)()
    }

    /// `flow_test_register_again()`: what a module that kept its registry gets from it now.
    @MainActor
    func registerAgain() -> Int32 {
        symbol("flow_test_register_again", as: (@convention(c) () -> Int32).self)()
    }

    /// `flow_test_register_node_again()`: what a module that kept its registry gets from it now; the C module's
    /// with TEST_NODE only.
    @MainActor
    func registerNodeAgain() -> Int32 {
        symbol("flow_test_register_node_again", as: (@convention(c) () -> Int32).self)()
    }

    private func symbol<Function>(_ name: String, as type: Function.Type) -> Function {
        // Loaded already: RTLD_NOLOAD only finds it, and the image is never unloaded, so the handle may go.
        guard let handle = dlopen(bundle.binary.path, RTLD_NOLOAD) else { preconditionFailure("\(name): not loaded") }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, name) else { preconditionFailure("\(name): not exported") }
        return unsafeBitCast(symbol, to: type)
    }

    /// Runs `tool` through xcrun; throws its standard error if it fails. Awaits its exit rather than blocking: the
    /// suites run on the main actor, where each blocking build delayed every other test, past a time limit under load.
    static func run(_ tool: String, _ arguments: [String]) async throws {
        try await run(URL(filePath: "/usr/bin/xcrun"), [tool] + arguments)
    }

    /// Runs `executable`, as `run(_:_:)` does a tool.
    static func run(_ executable: URL, _ arguments: [String]) async throws {
        let tool = arguments.first ?? executable.lastPathComponent
        let errors = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).log")
        guard FileManager.default.createFile(atPath: errors.path, contents: nil) else {
            throw TestModuleError(message: "\(tool): no log at \(errors.path)")
        }
        defer { try? FileManager.default.removeItem(at: errors) }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardError = try FileHandle(forWritingTo: errors)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        guard process.terminationStatus == 0 else {
            throw try TestModuleError(message: "\(tool): \(String(decoding: Data(contentsOf: errors), as: UTF8.self))")
        }
    }
}

/// The messages Flow logged under `category` since `start`; read off the main actor, as reading the store takes a second
/// or more.
@concurrent
func flowLogMessages(category: String, since start: Date) async throws -> [String] {
    let store = try OSLogStore(scope: .currentProcessIdentifier)
    return try store.getEntries(at: store.position(date: start))
        .compactMap { $0 as? OSLogEntryLog }
        .filter { $0.subsystem == "Flow" && $0.category == category }
        .map(\.composedMessage)
}

struct TestModuleError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

/// Records pushed frames and the calls that report a frame in flight gone.
final class RecordingFrameSink: FrameSink {
    private let pushed = Mutex<[VideoFrame]>([])
    private let decreaseCount = Atomic<Int>(0)

    var frames: [VideoFrame] { pushed.withLock { $0 } }
    var decreases: Int { decreaseCount.load(ordering: .relaxed) }

    func push(_ frame: VideoFrame) {
        pushed.withLock { $0.append(frame) }
    }

    func framesInFlightDidDecrease() {
        decreaseCount.wrappingAdd(1, ordering: .relaxed)
    }
}

/// Drops every frame, allocating nothing.
final class DiscardingFrameSink: FrameSink {
    func push(_ frame: VideoFrame) {}
    func framesInFlightDidDecrease() {}
}

/// Drops every write, allocating nothing.
final class DiscardingPCMSink: PCMSink {
    func write(_ samples: UnsafeBufferPointer<Float>, pts: MediaTime?) {}
}

/// Collects PCM writes.
final class RecordingPCMSink: PCMSink {
    private(set) var writes: [(samples: [Float], pts: MediaTime?)] = []

    func write(_ samples: UnsafeBufferPointer<Float>, pts: MediaTime?) {
        writes.append((Array(samples), pts))
    }
}

/// Packet bytes owned by a Swift object, as Flow's own demuxers make them; a weak reference sees their release.
final class PacketBytes: Sendable {
    // Immutable after init; freed in deinit.
    nonisolated(unsafe) let bytes: UnsafeMutableRawBufferPointer

    init(_ values: [UInt8]) {
        bytes = .allocate(byteCount: values.count, alignment: 1)
        bytes.copyBytes(from: values)
    }

    deinit {
        bytes.deallocate()
    }

    /// A packet of these bytes at `index` / 25 s.
    func packet(track: Int = 0, index: Int64 = 0, generation: UInt32 = 0, trimStart: Int32 = 0) -> Packet {
        Packet(
            trackIndex: track, pts: MediaTime(value: index, timescale: 25), dts: nil, duration: MediaTime(value: 1, timescale: 25),
            isKeyframe: true, bytes: UnsafeRawBufferPointer(bytes), owner: self, trim: SampleTrim(start: trimStart), generation: generation
        )
    }
}
