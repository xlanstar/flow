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
    // Only the command's usage: the error stays in view.
    let hint = error.command.map { "Usage: \($0.synopsis)\nSee flow-module help \($0.rawValue)." } ?? "See flow-module --help."
    fail("\(error)\n\(hint)", status: EX_USAGE)
}

do throws(ToolError) {
    switch invocation {
    case .help(let command):
        print(command?.help ?? Command.usage)
    case .version:
        print(Invocation.versionText)
    case .initialize(let template, let warning):
        if let warning { Tool.warn(warning) }
        try template.write()
        print(template.summary)
    case .build(let builder, let output):
        try print(builder.build(output: output).archive.path)
    case .pack(let packer, let output):
        try print(packer.pack(to: output, defaultDirectory: currentDirectory).archive.path)
    case .verify(let module):
        let manifest = try ModuleVerifier.verify(module.url(), warn: Tool.warn)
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
    case .catalogLint(let lint):
        try lint.run()
    }
} catch {
    fail(error.description, status: 1)
}
