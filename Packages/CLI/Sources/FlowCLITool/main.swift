import AppKit
import FlowCLI

// flow (docs/cli.md), in Flow.app/Contents/Helpers/.

func fail(_ message: String, status: Int32) -> Never {
    FileHandle.standardError.write(Data("flow: \(message)\n".utf8))
    exit(status)
}

/// The Flow.app this tool is in, so a development build opens itself; else the one LaunchServices knows.
func flowApp() -> URL? {
    let bundleIdentifier = "dev.lanstar.flow"
    // Usually reached through a symlink in PATH (Homebrew).
    if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if Bundle(url: app)?.bundleIdentifier == bundleIdentifier { return app }
    }
    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
}

func open(_ request: OpenRequest) async {
    // Checked here: Flow would only show an alert, and it cannot report back.
    if request.media.isFileURL {
        let path = request.media.path(percentEncoded: false)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { fail("no such file: \(path)", status: EX_NOINPUT) }
        guard !isDirectory.boolValue else { fail("is a directory: \(path)", status: EX_NOINPUT) }
    }
    guard let app = flowApp() else { fail("Flow.app not found", status: EX_UNAVAILABLE) }
    do {
        _ = try await NSWorkspace.shared.open([request.url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    } catch {
        fail("cannot open Flow: \(error.localizedDescription)", status: EX_UNAVAILABLE)
    }
}

let invocation: Invocation
do {
    let currentDirectory = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
    invocation = try Invocation(arguments: Array(CommandLine.arguments.dropFirst()), currentDirectory: currentDirectory)
} catch {
    fail("\(error)\n\n\(Invocation.usage)", status: EX_USAGE)
}

switch invocation {
case .help:
    print(Invocation.usage)
case .open(let request):
    await open(request)
case .command(let line):
    do {
        try CommandClient.run(line)
    } catch .notRunning {
        fail("Flow is not running", status: EX_UNAVAILABLE)
    } catch .failed(let message) {
        fail(message, status: 1)
    } catch .io(let message) {
        fail(message, status: EX_IOERR)
    }
}
