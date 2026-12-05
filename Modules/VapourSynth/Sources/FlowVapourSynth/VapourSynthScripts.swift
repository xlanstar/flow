import FlowModuleAPI
import Foundation
import Synchronization

/// The imported `.vpy` scripts, files in the module's storage named as imported; the `script` parameter of a
/// `vapoursynth.script` entry names one. Touches the disk only when called, never at activation.
final class VapourSynthScripts: Sendable {
    static let fileExtension = "vpy"

    /// `nil` where the host keeps no module files.
    let storage: (any ModuleStorage)?
    private let listed = Mutex<[String]>([])

    init(storage: (any ModuleStorage)?) {
        self.storage = storage
    }

    /// The names the last `refresh()`, import, or removal found, without reading the disk: what the node type offers.
    var names: [String] {
        listed.withLock { $0 }
    }

    /// Reads the imported scripts' names, sorted as Finder sorts them, and keeps them as `names`.
    @discardableResult
    func refresh() throws(VapourSynthError) -> [String] {
        let directory = try directory()
        let found: [String]
        do {
            found = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        } catch {
            throw .scriptFile(name: directory.lastPathComponent, reason: error.localizedDescription)
        }
        let names = found.filter(Self.isScript).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        listed.withLock { $0 = names }
        return names
    }

    /// Copies `file` in under its own name, replacing an imported script of that name; nodes made before keep the source
    /// they read. Returns the name.
    @discardableResult
    func importScript(from file: URL) throws(VapourSynthError) -> String {
        let name = file.lastPathComponent
        guard Self.isScript(name) else { throw .notAScript(name) }
        let destination = try directory().appending(path: name, directoryHint: .notDirectory)
        do {
            if FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: copy(file, nextTo: destination))
            } else {
                try FileManager.default.copyItem(at: file, to: destination)
            }
        } catch {
            throw .scriptFile(name: name, reason: error.localizedDescription)
        }
        try refresh()
        return name
    }

    /// Writes `source` over the imported script `name` in one step, so a node made meanwhile reads the old or the new
    /// source whole; nodes made before keep the source they read.
    func save(_ source: String, to name: String) throws(VapourSynthError) {
        let file = try url(of: name)
        guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { throw .scriptNotImported(name) }
        do {
            try Data(source.utf8).write(to: file, options: .atomic)
        } catch {
            throw .scriptFile(name: name, reason: error.localizedDescription)
        }
    }

    func remove(_ name: String) throws(VapourSynthError) {
        let file = try url(of: name)
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            throw .scriptFile(name: name, reason: error.localizedDescription)
        }
        try refresh()
    }

    /// The script `name` for a node: its source, named for tracebacks.
    func script(named name: String) throws(VapourSynthError) -> VapourSynthScript {
        guard !name.isEmpty else { throw .noScript }
        let file = try url(of: name)
        guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { throw .scriptNotImported(name) }
        do {
            return try VapourSynthScript(source: String(contentsOf: file, encoding: .utf8), name: name)
        } catch {
            throw .scriptFile(name: name, reason: error.localizedDescription)
        }
    }

    /// A `.vpy` name that stays in the directory: `NodeParameter.normalize` rejects the others in entries too.
    private static func isScript(_ name: String) -> Bool {
        !name.contains("/") && !name.hasPrefix(".") && (name as NSString).pathExtension.lowercased() == fileExtension
    }

    private func url(of name: String) throws(VapourSynthError) -> URL {
        guard Self.isScript(name) else { throw .scriptNotImported(name) }
        return try directory().appending(path: name, directoryHint: .notDirectory)
    }

    private func directory() throws(VapourSynthError) -> URL {
        guard let storage else { throw .noStorage }
        do {
            return try storage.directory()
        } catch {
            throw .scriptFile(name: "", reason: error.localizedDescription)
        }
    }

    /// A temporary copy beside `destination`, so `replaceItemAt` swaps it in on the same volume.
    private func copy(_ file: URL, nextTo destination: URL) throws -> URL {
        let temporary = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true
        ).appending(path: destination.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: temporary)
        return temporary
    }
}
