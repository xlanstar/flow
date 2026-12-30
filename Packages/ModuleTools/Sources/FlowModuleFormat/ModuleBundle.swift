public import Foundation
import Security

/// What the host loads, which a module must fit.
public struct HostSupport: Sendable {
    /// ABI majors with an adapter: the newest and the one before.
    public var abiMajors: ClosedRange<Int>
    /// `FLOW_CAP_*` the host implements.
    public var capabilities: Set<String>
    /// Binaries built for a newer macOS are rejected.
    public var systemVersion: OperatingSystemVersion

    public init(
        abiMajors: ClosedRange<Int>,
        capabilities: Set<String>,
        systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) {
        self.abiMajors = abiMajors
        self.capabilities = capabilities
        self.systemVersion = systemVersion
    }

    /// Throws unless the host loads modules of `manifest`'s ABI and has every capability it requires.
    public func check(_ manifest: ModuleManifest) throws(ModuleFormatError) {
        guard abiMajors.contains(manifest.abi) else { throw .unsupportedABI(manifest.abi) }
        let missing = manifest.requires.filter { !capabilities.contains($0) }
        guard missing.isEmpty else { throw .missingCapabilities(missing) }
    }

    /// What Flow of the same version loads, for checking a module without Flow (`flow-module verify`); FlowExternalTests
    /// keep it equal to the loader's.
    public static var flow: HostSupport {
        HostSupport(
            abiMajors: 0...0,
            capabilities: [
                "media.source", "media.demuxer", "video.decoder", "audio.decoder", "subtitle.decoder", "display.node",
                "display.node.metal4", "display.node.state", "display.sampler.metal4", "vocabulary.property", "node.type",
                "frame.node", "frame.node.metal4", "frame.node.window",
            ]
        )
    }
}

/// A `.flowmodule` bundle: `Contents/flowmodule.json`, exactly one dylib in `Contents/MacOS/` (the module), dylibs it
/// loads in `Contents/Frameworks/`, and `Contents/Resources/`.
public struct ModuleBundle: Sendable {
    public let url: URL
    public let manifest: ModuleManifest
    /// The module's dylib in `Contents/MacOS/`.
    public let binary: URL

    /// Reads the manifest and finds the binary, without reading the code: enough to list the module.
    public init(at url: URL) throws(ModuleFormatError) {
        self.url = url.standardizedFileURL
        manifest = try ModuleManifest(bundle: self.url)
        for directory in ["Contents/Resources", "Contents/Frameworks"] {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: self.url.appending(path: directory).path, isDirectory: &isDirectory),
               !isDirectory.boolValue {
                throw .invalidLayout("\(directory) is not a directory")
            }
        }
        let macOS = self.url.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
        let dylibs = ((try? FileManager.default.contentsOfDirectory(at: macOS, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "dylib" }
        guard dylibs.count == 1, let binary = dylibs.first else {
            throw .invalidLayout("Contents/MacOS must hold exactly one .dylib, found \(dylibs.count)")
        }
        self.binary = binary.standardizedFileURL
    }

    /// Checks what loading needs, short of loading: the ABI and capabilities against `host`; symlinks inside the bundle;
    /// arm64 macOS dylibs no newer than the host's system, the binary exporting `flow_module_v<abi>`; dylibs loaded
    /// only from the system or, through `@loader_path/`, from `Contents/Frameworks/`, with distinct install names; and an
    /// intact signature on each, ad hoc included (no identity is checked); and `.metallib` resources that read as Metal
    /// libraries.
    public func validate(for host: HostSupport) throws(ModuleFormatError) {
        try host.check(manifest)
        try StagingPath.checkTree(at: url)
        try checkMetalLibraries()

        let frameworks = StagingPath.realPath(url.appending(path: "Contents/Frameworks", directoryHint: .isDirectory))
        var pending = [binary]
        var visited: [URL] = []
        var installNames: Set<String> = []
        while let file = pending.popLast() {
            guard !visited.contains(file) else { continue }
            visited.append(file)
            let path = StagingPath.relativePath(of: file, in: url)
            let image = try MachOImage(contentsOf: file, path: path)
            if let minimum = image.minimumSystem, !Self.isAtMost(minimum, host.systemVersion) {
                throw .requiresNewerSystem(path: path, minimum: "\(minimum.majorVersion).\(minimum.minorVersion).\(minimum.patchVersion)")
            }
            if file == binary, !image.exports("_flow_module_v\(manifest.abi)") {
                throw .missingEntryPoint("flow_module_v\(manifest.abi)")
            }
            if let name = image.installName, !installNames.insert(name).inserted { throw .duplicateInstallName(name) }
            for dependency in image.dependencies where !Self.isSystem(dependency) {
                // dyld reuses a loaded image with the same install name (Flow's own FFmpeg), so only paths relative to
                // the loading binary resolve to the bundle's copy.
                guard dependency.hasPrefix("@loader_path/") else { throw .invalidDependency(path: path, dependency: dependency) }
                let target = file.deletingLastPathComponent().appending(path: String(dependency.dropFirst("@loader_path/".count)))
                guard let frameworks, let resolved = StagingPath.realPath(target), resolved.count > frameworks.count,
                      resolved.starts(with: frameworks)
                else { throw .invalidDependency(path: path, dependency: dependency) }
                pending.append(URL(filePath: NSString.path(withComponents: resolved)))
            }
            try Self.checkSignature(file, path: path)
        }
    }

    /// The UUIDs of the binary and the dylibs in `Contents/Frameworks/`, which crash reports name images by; files that
    /// do not read as arm64 dylibs are skipped.
    public func imageUUIDs() -> Set<UUID> {
        Set(imageFiles().compactMap { try? MachOImage(contentsOf: $0, path: $0.lastPathComponent).uuid })
    }

    /// The binary and the regular files in `Contents/Frameworks/`, the dylibs it may load.
    public func imageFiles() -> [URL] {
        var files = [binary]
        let frameworks = url.appending(path: "Contents/Frameworks", directoryHint: .isDirectory)
        if let items = FileManager.default.enumerator(at: frameworks, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let file as URL in items where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                files.append(file)
            }
        }
        return files
    }

    /// Each `.metallib` in `Contents/Resources/` is a regular file starting with `MTLB`, so a broken one fails here rather
    /// than when the module loads it; its contents are not read further.
    private func checkMetalLibraries() throws(ModuleFormatError) {
        let resources = url.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        guard let items = FileManager.default.enumerator(at: resources, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for case let file as URL in items where file.pathExtension == "metallib" {
            let isRegular = (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            let handle = isRegular ? try? FileHandle(forReadingFrom: file) : nil
            defer { try? handle?.close() }
            guard let magic = try? handle?.read(upToCount: 4), magic == Data("MTLB".utf8) else {
                throw .invalidMetalLibrary(StagingPath.relativePath(of: file, in: url))
            }
        }
    }

    /// Libraries of the OS, which every process shares: under `/usr/lib/` or `/System/`, but not the data volume's
    /// `/System/Volumes/`, and without `.` or `..` components that could lead elsewhere.
    private static func isSystem(_ path: String) -> Bool {
        (path.hasPrefix("/usr/lib/") || path.hasPrefix("/System/")) && !path.hasPrefix("/System/Volumes/")
            && !path.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    private static func isAtMost(_ version: OperatingSystemVersion, _ limit: OperatingSystemVersion) -> Bool {
        (version.majorVersion, version.minorVersion, version.patchVersion)
            <= (limit.majorVersion, limit.minorVersion, limit.patchVersion)
    }

    private static func checkSignature(_ file: URL, path: String) throws(ModuleFormatError) {
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(file as CFURL, [], &code)
        if status == errSecSuccess, let code {
            status = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil)
        }
        guard status == errSecSuccess else { throw .invalidSignature(path: path, status: status) }
    }
}
