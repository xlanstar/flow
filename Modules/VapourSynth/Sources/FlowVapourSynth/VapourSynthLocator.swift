import Darwin
import Foundation

/// A VapourSynth install: VS is a Python package, so its `libvsscript.dylib` sits in a Python's `site-packages`.
struct VapourSynthInstallation: Sendable, Equatable {
    /// `…/lib/python3.N/site-packages/vapoursynth/libvsscript.dylib`, symlinks resolved: VSScript looks itself up in
    /// `vapoursynth.toml` by the path it was loaded from, which `vapoursynth config` writes resolved.
    let library: String
    /// `<prefix>/bin/python3.N` of that `site-packages`, symlinks kept: a venv's interpreter is a symlink that finds its
    /// `pyvenv.cfg` by the path it was started from.
    let python: String
    /// The release, e.g. `82`, from the package's `vapoursynth-82.dist-info`; `nil` if pip did not record one.
    var release: String?

    init(library: String, python: String, release: String? = nil) {
        self.library = library
        self.python = python
        self.release = release
    }

    /// `3.15` of `python3.15`.
    var pythonVersion: String {
        String(URL(filePath: python).lastPathComponent.dropFirst("python".count))
    }
}

/// Why VapourSynth cannot run; shown in the module's tab and logs.
enum VapourSynthUnavailable: Error, Sendable, Equatable, CustomStringConvertible {
    /// No `libvsscript.dylib` at any of the paths.
    case notInstalled(searched: [String])
    /// The library is not in a `lib/python3.N/site-packages/vapoursynth` directory, or that Python is missing.
    case pythonNotFound(library: String, python: String?)
    /// `vapoursynth config` did not record the Python for the library in `vapoursynth.toml`.
    case notConfigured(library: String, output: String)
    case loadFailed(library: String, reason: String)
    /// VSScript could not start Python or import the `vapoursynth` module, or does not provide the API version.
    case initializationFailed(String)
    /// The core is older than API `required` (major << 16 | minor).
    case unsupportedVersion(required: Int32)
    /// Python cannot be unloaded, so a process loads one VapourSynth for good.
    case anotherLibraryLoaded(String)

    var description: String {
        switch self {
        case .notInstalled(let searched):
            "VapourSynth is not installed (looked for \(searched.joined(separator: ", "))); install it with `brew install vapoursynth`"
        case .pythonNotFound(let library, let python?):
            "no Python at \(python) for \(library)"
        case .pythonNotFound(let library, nil):
            "\(library) is not in a Python site-packages directory"
        case .notConfigured(let library, let output):
            "`vapoursynth config` did not configure \(library)" + (output.isEmpty ? "" : ": \(output)")
        case .loadFailed(let library, let reason):
            "cannot load \(library): \(reason)"
        case .initializationFailed(let reason):
            "VapourSynth failed to start: \(reason)"
        case .unsupportedVersion(let required):
            "VapourSynth is older than API \(required >> 16).\(required & 0xFFFF)"
        case .anotherLibraryLoaded(let library):
            "\(library) is already loaded; restart Flow to use another VapourSynth"
        }
    }
}

/// Finds VapourSynth and makes sure VSScript can find its Python.
struct VapourSynthLocator: Sendable {
    /// `libvsscript.dylib` set by the user; `nil` searches `homebrewPrefix`.
    var libraryPath: String?
    var homebrewPrefix = "/opt/homebrew"
    /// Where VSScript reads `vapoursynth.toml`: `$XDG_CONFIG_HOME/vapoursynth`, else `~/.config/vapoursynth`.
    var configurationDirectory = VapourSynthLocator.defaultConfigurationDirectory

    static var defaultConfigurationDirectory: String {
        let environment = ProcessInfo.processInfo.environment
        let base = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (environment["HOME"] ?? NSHomeDirectory()) + "/.config"
        return base + "/vapoursynth"
    }

    /// The `lib` directories searched without `libraryPath`: the `vapoursynth` formula's own venv, then Homebrew's
    /// Pythons (`pip install vapoursynth`).
    private var searchRoots: [String] { ["\(homebrewPrefix)/opt/vapoursynth/libexec/lib", "\(homebrewPrefix)/lib"] }

    /// The libraries in `searchRoots`, newest Python first.
    func candidates() -> [String] {
        searchRoots.flatMap { root in
            Self.pythonDirectories(in: root).map { "\(root)/\($0)/site-packages/vapoursynth/libvsscript.dylib" }
        }
    }

    /// Background only, never at module activation on the main actor: may run `vapoursynth config`, a Python process.
    func locate() throws(VapourSynthUnavailable) -> VapourSynthInstallation {
        let searched = libraryPath.map { [$0] } ?? candidates()
        guard let found = searched.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            let patterns = searchRoots.map { "\($0)/python3.*/site-packages/vapoursynth/libvsscript.dylib" }
            throw .notInstalled(searched: libraryPath.map { [$0] } ?? patterns)
        }
        let library = URL(filePath: found).resolvingSymlinksInPath().path(percentEncoded: false)
        guard let python = Self.python(for: library) else { throw .pythonNotFound(library: library, python: nil) }
        guard FileManager.default.isExecutableFile(atPath: python) else {
            throw .pythonNotFound(library: library, python: python)
        }
        let installation = VapourSynthInstallation(library: library, python: python, release: Self.release(of: library))
        if !isConfigured(installation) {
            let output = configure(installation)
            guard isConfigured(installation) else { throw .notConfigured(library: library, output: output) }
        }
        return installation
    }

    /// `python3.N` directories in `root`, highest N first.
    private static func pythonDirectories(in root: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        return names.compactMap { name -> (String, Int)? in
            guard name.hasPrefix("python3."), let minor = Int(name.dropFirst("python3.".count)) else { return nil }
            return (name, minor)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    /// `<prefix>/bin/python3.N` for `<prefix>/lib/python3.N/site-packages/vapoursynth/libvsscript.dylib`.
    static func python(for library: String) -> String? {
        let components = URL(filePath: library).pathComponents
        guard components.count >= 6, components[components.count - 3] == "site-packages",
              components[components.count - 5] == "lib", components[components.count - 4].hasPrefix("python3.") else {
            return nil
        }
        let prefix = NSString.path(withComponents: Array(components.dropLast(5)))
        return "\(prefix)/bin/\(components[components.count - 4])"
    }

    /// `82` of the `vapoursynth-82.dist-info` next to the library's package directory.
    static func release(of library: String) -> String? {
        let sitePackages = URL(filePath: library).deletingLastPathComponent().deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: sitePackages.path(percentEncoded: false))) ?? []
        return names.lazy.compactMap { name -> String? in
            let lowercased = name.lowercased()
            guard lowercased.hasPrefix("vapoursynth-"), lowercased.hasSuffix(".dist-info") else { return nil }
            return String(name.dropFirst("vapoursynth-".count).dropLast(".dist-info".count))
        }.first
    }

    /// Whether `vapoursynth.toml` names a Python for the library that VSScript accepts: its line is
    /// `"<library>" = ["<python>","<libpython>","<mtime of python>"]`, read as VSScript reads it.
    func isConfigured(_ installation: VapourSynthInstallation) -> Bool {
        guard let contents = try? String(contentsOfFile: configurationDirectory + "/vapoursynth.toml", encoding: .utf8) else {
            return false
        }
        for line in contents.split(separator: "\n") where !line.hasPrefix("#") {
            let strings = Self.quotedStrings(in: line)
            guard strings.count >= 4, strings[0] == installation.library else { continue }
            var status = stat()
            guard stat(strings[1], &status) == 0, String(status.st_mtimespec.tv_sec) == strings[3] else { continue }
            return FileManager.default.fileExists(atPath: strings[2])
        }
        return false
    }

    /// The double-quoted strings of a TOML line, backslash escapes removed (VSScript's `unescapeTOMLString`).
    private static func quotedStrings(in line: Substring) -> [String] {
        var strings: [String] = []
        var current: String?
        var escaped = false
        for character in line {
            guard var string = current else {
                if character == "\"" { current = "" }
                continue
            }
            if escaped {
                string.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                strings.append(string)
                current = nil
                continue
            } else {
                string.append(character)
            }
            current = string
        }
        return strings
    }

    /// Runs `vapoursynth config` with the install's Python, which records it in `vapoursynth.toml`. VSScript would
    /// otherwise run it itself through `system()`, from Flow's process and with the app's `PATH`, which lacks Homebrew.
    /// Returns its output for the error.
    private func configure(_ installation: VapourSynthInstallation) -> String {
        let process = Process()
        process.executableURL = URL(filePath: installation.python)
        process.arguments = ["-m", "vapoursynth", "config"]
        var environment = ProcessInfo.processInfo.environment
        environment["XDG_CONFIG_HOME"] = URL(filePath: configurationDirectory).deletingLastPathComponent().path(percentEncoded: false)
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return error.localizedDescription
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
