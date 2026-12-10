import FlowModuleFormat
import Foundation

// flow-module (docs/architecture/modules.md#sdk): exits 0 on success, 64 for an invalid invocation, 1 otherwise.

func fail(_ message: String, status: Int32) -> Never {
    FileHandle.standardError.write(Data("flow-module: \(message)\n".utf8))
    exit(status)
}

let currentDirectory = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
let invocation: Invocation
do {
    invocation = try Invocation(arguments: Array(CommandLine.arguments.dropFirst()), currentDirectory: currentDirectory)
} catch {
    fail("\(error)\n\n\(Invocation.usage)", status: EX_USAGE)
}

do throws(ToolError) {
    switch invocation {
    case .help:
        print(Invocation.usage)
    case .version:
        print(Invocation.versionText)
    case .initialize(let template, let warning):
        if let warning { FileHandle.standardError.write(Data("flow-module: warning: \(warning)\n".utf8)) }
        try template.write()
        print("Created \(template.projectName) in \(template.directory.path); build it with flow-module build")
    case .build(let builder, let output):
        try print(builder.build(output: output).archive.path)
    case .pack(let packer, let output):
        try print(packer.pack(to: output, defaultDirectory: currentDirectory).archive.path)
    case .verify(let url):
        let manifest = try ModuleVerifier.verify(url)
        print("\(manifest.id) \(manifest.version): ok")
    case .run(let launcher):
        try launcher.run()
    case .install(let handoff):
        try handoff.run()
    case .test(let test):
        try test.run()
    case .checksum(let files):
        for file in files {
            try print("\(Checksum.sha256(of: file))  \(file.path)")
        }
    }
} catch {
    fail(error.description, status: 1)
}
