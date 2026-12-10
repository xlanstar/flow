import FlowModuleFormat
import Foundation

/// `flow-module init`: a SwiftPM package of a module that `flow-module build` packs, in Swift with FlowModuleSDK or in
/// C with flow_module.h (the SDK's FlowModuleABI).
struct ModuleTemplate: Equatable {
    enum Language: Equatable {
        case swift
        // swiftlint:disable:next identifier_name - the language's name.
        case c
    }

    /// The SDK the package depends on; scripts/check-sdk-version.sh keeps it equal to Packages/ModuleSDK/VERSION.
    static let sdkVersion = "0.3.0"
    static let sdkDependency = #".package(url: "https://github.com/xlanstar/flow-module-sdk", from: "\#(sdkVersion)")"#

    var directory: URL
    var language: Language
    var id: String
    /// The manifest's `name`; the directory's name if `nil`.
    var name: String?

    /// The package, product, and target name: the directory's name as a Swift identifier, e.g. `my-av1` → `MyAv1`.
    var targetName: String {
        let words = directory.lastPathComponent.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        let name = words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        return name.first?.isLetter == true ? name : "Module\(name)"
    }

    /// Paths relative to `directory`, and their contents.
    func files() throws(ToolError) -> [(path: String, contents: String)] {
        let target = targetName
        let name = name ?? directory.lastPathComponent
        do {
            try ModuleManifest.checkID(id)
        } catch {
            throw ToolError(error.description)
        }
        guard !name.isEmpty else { throw ToolError("the name is empty") }
        var files = [
            (".gitignore", "/.build\n/.swiftpm\n"),
            (PackageBuilder.manifestName, Self.manifest(id: id, name: name)),
        ]
        switch language {
        case .swift:
            files += [
                ("Package.swift", Self.swiftPackage(target)),
                ("Sources/\(target)/\(target).swift", Self.swiftModule(target)),
                ("Tests/\(target)Tests/\(target)Tests.swift", Self.swiftTests(target, id: id)),
            ]
        case .c:
            files += [("Package.swift", Self.cPackage(target)), ("Sources/\(target)/\(target).c", Self.cModule)]
        }
        return files
    }

    /// Writes the files, refusing to replace any.
    func write() throws(ToolError) {
        let files = try files()
        for file in files where FileManager.default.fileExists(atPath: directory.appending(path: file.path).path) {
            throw ToolError("\(file.path) already exists in \(directory.path)")
        }
        for file in files {
            let url = directory.appending(path: file.path)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try file.contents.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                throw ToolError("cannot write \(url.path): \(error.localizedDescription)")
            }
        }
    }

    private static func manifest(id: String, name: String) -> String {
        """
        {
          "id": \(json(id)),
          "name": \(json(name)),
          "version": "0.1.0",
          "abi": 0
        }

        """
    }

    private static func json(_ string: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: string, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    private static func swiftPackage(_ target: String) -> String {
        """
        // swift-tools-version: 6.2
        import PackageDescription

        let package = Package(
            name: "\(target)",
            platforms: [.macOS(.v26)],
            products: [
                // `flow-module build` packs it with flowmodule.json into a .flowmodule.
                .library(name: "\(target)", type: .dynamic, targets: ["\(target)"]),
            ],
            dependencies: [
                \(sdkDependency),
            ],
            targets: [
                .target(name: "\(target)", dependencies: [.product(name: "FlowModuleSDK", package: "flow-module-sdk")]),
                .testTarget(
                    name: "\(target)Tests",
                    dependencies: ["\(target)", .product(name: "FlowModuleSDKTesting", package: "flow-module-sdk")]
                ),
            ]
        )

        """
    }

    private static func swiftModule(_ target: String) -> String {
        """
        import FlowModuleSDK

        /// The entry point: Flow calls it once, on the main thread.
        @_cdecl("flow_module_v0")
        public func flowModuleV0(host: UnsafeRawPointer?, module: UnsafeMutableRawPointer?, error: UnsafeMutableRawPointer?) -> Int32 {
            FlowModuleSDK.entry(\(target)Module.self, host: host, module: module, error: error)
        }

        final class \(target)Module: FlowModule {
            /// The capabilities of the components it registers, e.g. `.videoDecoder`.
            static let uses: Set<Capability> = []

            let host: ModuleHost

            init(host: ModuleHost) {
                self.host = host
            }

            func activate(_ components: ComponentRegistry) throws {
                // Register components here, e.g. `try components.register(MyVideoDecoderFactory())`; their ids start
                // with the module's id and a dot.
                host.log(.info, "activated")
            }
        }

        """
    }

    private static func swiftTests(_ target: String, id: String) -> String {
        """
        import FlowModuleSDK
        import FlowModuleSDKTesting
        @testable import \(target)
        import Testing

        @MainActor
        struct \(target)Tests {
            @Test func activates() throws {
                // A closure: passing flowModuleV0 itself would define flow_module_v0 again in the tests.
                let host = try TestHost(moduleID: \(json(id)), entry: { FlowModuleSDK.entry(\(target)Module.self, host: $0, module: $1, error: $2) })
                try host.activate()
                #expect(host.logs == [TestHost.LogEntry(.info, "activated")])
            }
        }

        """
    }

    private static func cPackage(_ target: String) -> String {
        """
        // swift-tools-version: 6.2
        import PackageDescription

        let package = Package(
            name: "\(target)",
            platforms: [.macOS(.v26)],
            products: [
                // `flow-module build` packs it with flowmodule.json into a .flowmodule.
                .library(name: "\(target)", type: .dynamic, targets: ["\(target)"]),
            ],
            dependencies: [
                \(sdkDependency),
            ],
            targets: [
                // A module exports only its entry point, so it has no public headers.
                .target(
                    name: "\(target)",
                    dependencies: [.product(name: "FlowModuleABI", package: "flow-module-sdk")],
                    publicHeadersPath: "."
                ),
            ]
        )

        """
    }

    private static let cModule = """
    #include <flow_module.h>

    static const FlowHost *flow_host;

    static int32_t activate(void *ctx, const FlowComponentRegistry *registry, FlowError *error) {
        (void)ctx;
        (void)registry;
        (void)error;
        // Register components here, e.g. registry->register_video_decoder(registry->ctx, &info, &factory, error), with
        // ids that start with FlowHost.module_id and a dot, and list their capabilities in FlowModule.uses.
        flow_host->log(flow_host->ctx, FLOW_LOG_INFO, (FlowStr)FLOW_STR("activated"));
        return FLOW_OK;
    }

    /// The entry point: Flow calls it once, on the main thread.
    int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *error) {
        (void)error;
        flow_host = host;
        module->activate = activate;
        return FLOW_OK;
    }

    """
}
