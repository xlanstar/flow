import FlowModuleFormat
import Foundation

/// `flow-module init`: a module project that `flow-module build` packs, from a template in `SDK/` embedded as
/// `SDKFiles`. The templates name the module `MyModule` (`my_module` in Rust); `init` replaces those in paths and
/// contents, and writes the manifest.
struct ModuleTemplate: Equatable {
    enum Language: String, CaseIterable {
        /// A SwiftPM package with FlowModuleSDK (SDK/swift-template).
        case swift
        /// A SwiftPM package of a C target with flow_module.h (SDK/c/template).
        // swiftlint:disable:next identifier_name - the language's name.
        case c
        /// A Cargo package of a `cdylib` (SDK/rust/template).
        case rust
        /// A CMake project fetching flow_module.h from the SDK (SDK/cpp/template).
        case cpp

        /// The name `init` shows.
        var title: String {
            switch self {
            case .swift: "Swift"
            case .c: "C"
            case .rust: "Rust"
            case .cpp: "C++"
            }
        }

        var files: [(path: String, contents: String)] {
            switch self {
            case .swift: SDKFiles.swiftTemplate
            case .c: SDKFiles.cTemplate
            case .rust: SDKFiles.rustTemplate
            case .cpp: SDKFiles.cppTemplate
            }
        }
    }

    /// The SDKs the templates depend on; scripts/check-sdk-version.sh keeps them equal to Packages/ModuleSDK/VERSION
    /// and SDK/rust/VERSION.
    static let swiftSDKVersion = "0.4.0"
    static let rustSDKVersion = "0.2.0"

    var directory: URL
    var language: Language
    var id: String
    /// The manifest's `name`; `displayName` if `nil`.
    var name: String?
    /// A Flow checkout whose SDK the project uses instead of the released one.
    var sdk: URL?
    /// `directory` as the author gave it, for the next steps; `nil` for the current directory.
    var givenPath: String?

    /// The directory's name in ASCII words, e.g. `my-av1` → `my`, `av1`.
    private var words: [Substring] {
        directory.lastPathComponent.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
    }

    /// The package, product, and target name: the directory's name as a Swift identifier, e.g. `my-av1` → `MyAv1`.
    var targetName: String {
        let name = words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        return name.first?.isLetter == true ? name : "Module\(name)"
    }

    /// The Rust package and library name: the directory's name in snake case, e.g. `my-av1` → `my_av1`.
    var crateName: String {
        let name = words.map { $0.lowercased() }.joined(separator: "_")
        return name.first?.isLetter == true ? name : "module_\(name)"
    }

    /// The Swift and Rust templates' module type: `targetName` and `Module`, unless it ends with it already.
    var typeName: String {
        targetName.hasSuffix("Module") ? targetName : "\(targetName)Module"
    }

    /// What the project names the module: `crateName` in Rust, else `targetName`.
    var projectName: String {
        language == .rust ? crateName : targetName
    }

    /// The Swift template's module alias of FlowModuleSDK, after the module's id: `.` becomes `_`, `-` `__`, e.g.
    /// `com.example.my-av1` → `FlowModuleSDK_com_example_my__av1`. The SDK's classes are named after it in the ObjC
    /// runtime, which would otherwise find each in every Swift module Flow loads.
    static func sdkAlias(id: String) -> String {
        "FlowModuleSDK_" + id.replacingOccurrences(of: "-", with: "__").replacingOccurrences(of: ".", with: "_")
    }

    /// The default `name`: the directory's words capitalized, e.g. `hello-c` → `Hello C`.
    var displayName: String {
        let words = directory.lastPathComponent.split { !($0.isLetter || $0.isNumber) }
        return words.isEmpty ? directory.lastPathComponent : words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// Paths relative to `directory`, and their contents.
    func files() throws(ToolError) -> [(path: String, contents: String)] {
        let name = name ?? displayName
        do {
            try ModuleManifest.checkID(id)
        } catch {
            throw ToolError(error.description)
        }
        guard !name.isEmpty else { throw ToolError("the name is empty") }
        let local = try sdk.map { sdk throws(ToolError) in try localSDK(sdk) }
        let replace = { (text: String) in
            text.replacingOccurrences(of: "MyModuleModule", with: typeName).replacingOccurrences(of: "MyModule", with: targetName)
                .replacingOccurrences(of: "my_module", with: crateName).replacingOccurrences(of: "com.example.mymodule", with: id)
                .replacingOccurrences(of: Self.sdkAlias(id: "com.example.mymodule"), with: Self.sdkAlias(id: id))
        }
        let files = language.files.map { file in
            let contents = replace(file.contents)
            return if let local, local.path == file.path { (replace(file.path), local.edit(contents)) } else { (replace(file.path), contents) }
        }
        return [(PackageBuilder.manifestName, Self.manifest(id: id, name: name))] + files
    }

    /// The template's file that names the SDK, and its edit to use the SDK of the Flow checkout at `checkout` instead.
    private func localSDK(_ checkout: URL) throws(ToolError) -> (path: String, edit: (String) -> String) {
        let release = "https://github.com/xlanstar/flow-module-sdk"
        let swift = checkout.appending(path: "Packages/ModuleSDK")
        let rust = checkout.appending(path: "SDK/rust/flow-module-sdk")
        let (sdk, manifest) = language == .rust ? (rust, "Cargo.toml") : (swift, "Package.swift")
        guard FileManager.default.fileExists(atPath: sdk.appending(path: manifest).path) else {
            throw ToolError("\(checkout.path) is not a Flow checkout: it has no \(sdk.path.dropFirst(checkout.path.count + 1))")
        }
        let path = Self.json(sdk.path)
        switch language {
        case .swift, .c:
            return ("Package.swift", { text in
                // A local package is named after its directory.
                text.replacingOccurrences(of: #".package(url: "\#(release)", from: "\#(Self.swiftSDKVersion)")"#, with: ".package(path: \(path))")
                    .replacingOccurrences(of: #"package: "flow-module-sdk""#, with: #"package: "ModuleSDK""#)
            })
        case .rust:
            return ("Cargo.toml", { text in
                text + "\n# The SDK of a Flow checkout (flow-module init --sdk).\n[patch.crates-io]\nflow-module-sdk = { path = \(path) }\n"
            })
        case .cpp:
            return ("CMakeLists.txt", { text in
                text.replacingOccurrences(
                    of: "FetchContent_MakeAvailable(flow_module_sdk)",
                    with: "# The SDK of a Flow checkout (flow-module init --sdk).\nset(FETCHCONTENT_SOURCE_DIR_FLOW_MODULE_SDK \(path))\n"
                        + "FetchContent_MakeAvailable(flow_module_sdk)"
                )
            })
        }
    }

    /// What `init` prints once it wrote the files: what it made, and the commands to build and test it.
    var summary: String {
        let unitTests = "unit tests, with a fake Flow"
        var steps = givenPath.map { [("cd \(Self.shellQuoted($0))", "")] } ?? []
        switch language {
        case .swift, .c: steps.append(("swift test", unitTests))
        case .rust: steps.append(("cargo test", unitTests))
        case .cpp: break
        }
        steps.append(("flow-module build", "\(PackageBuilder.outputDirectory)/\(id)-\(Self.initialVersion).flowmodule"))
        if language == .cpp { steps.append(("ctest --test-dir .build/cmake", unitTests)) }
        steps += [("flow-module test", "checks it through Flow's loader"), ("flow-module run", "opens it in a new Flow")]
        let width = steps.map(\.0.count).max() ?? 0
        let lines = steps.map { command, comment in
            comment.isEmpty ? "  \(command)" : "  \(command.padding(toLength: width, withPad: " ", startingAt: 0))  # \(comment)"
        }
        let made = "Created \(projectName): a \(language.title) module, id \(id), name \(Self.json(name ?? displayName)) (see flowmodule.json)."
        return ([made, "Next:"] + lines).joined(separator: "\n")
    }

    private static func shellQuoted(_ text: String) -> String {
        text.wholeMatch(of: /[A-Za-z0-9._\/~+-]+/) != nil ? text : "'\(text.replacingOccurrences(of: "'", with: #"'\''"#))'"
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

    private static let initialVersion = "0.1.0"

    private static func manifest(id: String, name: String) -> String {
        """
        {
          "id": \(json(id)),
          "name": \(json(name)),
          "version": "\(initialVersion)",
          "abi": 0
        }

        """
    }

    private static func json(_ string: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: string, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }
}
