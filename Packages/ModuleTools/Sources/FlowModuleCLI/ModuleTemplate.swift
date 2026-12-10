import FlowModuleFormat
import Foundation

/// `flow-module init`: a module project that `flow-module build` packs, from a template in `SDK/` embedded as
/// `SDKFiles`. The templates name the module `MyModule` (`my_module` in Rust) with the id `com.example.mymodule`;
/// `init` replaces those in paths and contents, and writes the manifest.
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

        var files: [(path: String, contents: String)] {
            switch self {
            case .swift: SDKFiles.swiftTemplate
            case .c: SDKFiles.cTemplate
            case .rust: SDKFiles.rustTemplate
            case .cpp: SDKFiles.cppTemplate
            }
        }
    }

    /// The SDK the templates depend on; scripts/check-sdk-version.sh keeps it equal to Packages/ModuleSDK/VERSION.
    static let sdkVersion = "0.3.0"

    var directory: URL
    var language: Language
    var id: String
    /// The manifest's `name`; the directory's name if `nil`.
    var name: String?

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

    /// What the project names the module: `crateName` in Rust, else `targetName`.
    var projectName: String {
        language == .rust ? crateName : targetName
    }

    /// Paths relative to `directory`, and their contents.
    func files() throws(ToolError) -> [(path: String, contents: String)] {
        let name = name ?? directory.lastPathComponent
        do {
            try ModuleManifest.checkID(id)
        } catch {
            throw ToolError(error.description)
        }
        guard !name.isEmpty else { throw ToolError("the name is empty") }
        // The id last: the template's contains neither name, and the author's may.
        let replace = { (text: String) in
            text.replacingOccurrences(of: "MyModule", with: targetName)
                .replacingOccurrences(of: "my_module", with: crateName)
                .replacingOccurrences(of: "com.example.mymodule", with: id)
        }
        return [(PackageBuilder.manifestName, Self.manifest(id: id, name: name))] + language.files.map { (replace($0.path), replace($0.contents)) }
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
}
