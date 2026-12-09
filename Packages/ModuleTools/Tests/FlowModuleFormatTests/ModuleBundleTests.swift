import FlowModuleFormat
import Foundation
import Testing

struct ModuleBundleTests {
    let host = HostSupport(abiMajors: 0...0, capabilities: ["video.decoder", "media.demuxer"])

    private func validate(_ fixture: ModuleFixture, for host: HostSupport? = nil) throws(ModuleFormatError) {
        try ModuleBundle(at: fixture.root).validate(for: host ?? self.host)
    }

    @Test func acceptsAValidBundle() throws {
        let fixture = try ModuleFixture()
        let bundle = try ModuleBundle(at: fixture.root)
        #expect(bundle.manifest.id == "com.example.fixture")
        #expect(bundle.binary.lastPathComponent == "Module.dylib")
        try bundle.validate(for: host)
    }

    @Test func acceptsAUniversalBinary() throws {
        try validate(ModuleFixture(compilerArguments: ["-arch", "x86_64", "-arch", "arm64"]))
    }

    /// Without chained fixups, exports are in LC_DYLD_INFO_ONLY rather than LC_DYLD_EXPORTS_TRIE.
    @Test func readsExportsWithoutChainedFixups() throws {
        try validate(ModuleFixture(compilerArguments: ["-Wl,-no_fixup_chains"]))
    }

    @Test func requiresOneDylibInMacOS() throws {
        let fixture = try ModuleFixture()
        try fixture.compile("int other(void) { return 0; }", to: "Contents/MacOS/Other.dylib")
        #expect(throws: ModuleFormatError.invalidLayout("Contents/MacOS must hold exactly one .dylib, found 2")) {
            try ModuleBundle(at: fixture.root)
        }
        try FileManager.default.removeItem(at: fixture.url("Contents/MacOS"))
        #expect(throws: ModuleFormatError.invalidLayout("Contents/MacOS must hold exactly one .dylib, found 0")) {
            try ModuleBundle(at: fixture.root)
        }
    }

    @Test func rejectsAFileForResources() throws {
        let fixture = try ModuleFixture()
        try FileManager.default.removeItem(at: fixture.url("Contents/Resources"))
        try Data().write(to: fixture.url("Contents/Resources"))
        #expect(throws: ModuleFormatError.invalidLayout("Contents/Resources is not a directory")) { try ModuleBundle(at: fixture.root) }
    }

    /// Only the magic is read: Flow does not load a module's metallib, the module does.
    @Test func checksMetalLibraries() throws {
        let fixture = try ModuleFixture()
        try FileManager.default.createDirectory(at: fixture.url("Contents/Resources/Shaders"), withIntermediateDirectories: true)
        try Data("MTLB and the rest".utf8).write(to: fixture.url("Contents/Resources/Shaders/A.metallib"))
        try Data("not a library".utf8).write(to: fixture.url("Contents/Resources/notes.txt"))
        try validate(fixture)

        try Data("MTL".utf8).write(to: fixture.url("Contents/Resources/B.metallib"))
        #expect(throws: ModuleFormatError.invalidMetalLibrary("Contents/Resources/B.metallib")) { try validate(fixture) }
        try FileManager.default.removeItem(at: fixture.url("Contents/Resources/B.metallib"))
        try FileManager.default.createSymbolicLink(atPath: fixture.url("Contents/Resources/C.metallib").path, withDestinationPath: "Shaders/A.metallib")
        #expect(throws: ModuleFormatError.invalidMetalLibrary("Contents/Resources/C.metallib")) { try validate(fixture) }
    }

    @Test func rejectsAnABIWithoutAdapter() throws {
        let fixture = try ModuleFixture()
        #expect(throws: ModuleFormatError.unsupportedABI(0)) {
            try validate(fixture, for: HostSupport(abiMajors: 1...2, capabilities: host.capabilities))
        }
    }

    @Test func rejectsMissingCapabilities() throws {
        var manifest = ModuleFixture.manifest
        manifest["requires"] = ["video.decoder", "subtitles.decoder", "x-presenter"]
        let fixture = try ModuleFixture(manifest: manifest)
        #expect(throws: ModuleFormatError.missingCapabilities(["subtitles.decoder", "x-presenter"])) { try validate(fixture) }
    }

    @Test func requiresTheEntryPointOfItsABI() throws {
        var manifest = ModuleFixture.manifest
        manifest["abi"] = 1
        let fixture = try ModuleFixture(manifest: manifest)
        #expect(throws: ModuleFormatError.missingEntryPoint("flow_module_v1")) {
            try validate(fixture, for: HostSupport(abiMajors: 0...1, capabilities: []))
        }
        try validate(ModuleFixture(manifest: manifest, entryABI: 1), for: HostSupport(abiMajors: 0...1, capabilities: []))
    }

    @Test func rejectsAnotherArchitecture() throws {
        let fixture = try ModuleFixture(compilerArguments: ["-arch", "x86_64"])
        #expect(throws: ModuleFormatError.invalidBinary(path: "Contents/MacOS/Module.dylib", reason: "not an arm64 Mach-O")) {
            try validate(fixture)
        }
    }

    private func isInvalidBinary(_ error: any Error) -> Bool {
        if case ModuleFormatError.invalidBinary(path: "Contents/MacOS/Module.dylib", _) = error { true } else { false }
    }

    /// The offset and size of each load command of a thin arm64 Mach-O.
    private func loadCommands(_ bytes: Data) -> [(offset: Int, size: Int)] {
        let word = { (offset: Int) in Int(bytes[offset..<offset + 4].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }) }
        var commands: [(offset: Int, size: Int)] = []
        var offset = 32
        for _ in 0..<word(16) {
            commands.append((offset, word(offset + 4)))
            offset += word(offset + 4)
        }
        return commands
    }

    /// A cut download fails validation instead of crashing Flow, wherever it ends, e.g. inside a dylib's name. Reading
    /// past the end hung rather than trapped, hence the limit.
    @Test(.timeLimit(.minutes(1)))
    func rejectsATruncatedBinary() throws {
        let fixture = try ModuleFixture()
        let binary = fixture.url("Contents/MacOS/Module.dylib")
        let bytes = try Data(contentsOf: binary)
        for length in [0, 16] + loadCommands(bytes).map({ $0.offset + $0.size - 1 }) {
            try bytes.prefix(length).write(to: binary)
            #expect(performing: { try validate(fixture) }, throws: isInvalidBinary)
        }
    }

    /// A load command too short for its struct, here LC_BUILD_VERSION, is malformed.
    @Test func rejectsAShortLoadCommand() throws {
        let fixture = try ModuleFixture()
        let binary = fixture.url("Contents/MacOS/Module.dylib")
        var bytes = try Data(contentsOf: binary)
        let buildVersion = try #require(loadCommands(bytes).first { bytes[$0.offset] == 0x32 })
        let offset = buildVersion.offset
        bytes.replaceSubrange(offset + 4..<offset + 8, with: [8, 0, 0, 0])
        try bytes.write(to: binary)
        #expect(throws: ModuleFormatError.invalidBinary(path: "Contents/MacOS/Module.dylib", reason: "malformed LC_BUILD_VERSION")) {
            try validate(fixture)
        }
    }

    @Test func rejectsANewerSystem() throws {
        let fixture = try ModuleFixture()
        let older = HostSupport(abiMajors: 0...0, capabilities: [], systemVersion: OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0))
        #expect(throws: ModuleFormatError.requiresNewerSystem(path: "Contents/MacOS/Module.dylib", minimum: "26.0.0")) {
            try validate(fixture, for: older)
        }
    }

    @Test func rejectsAChangedBinary() throws {
        let fixture = try ModuleFixture()
        let binary = fixture.url("Contents/MacOS/Module.dylib")
        var bytes = try Data(contentsOf: binary)
        let marker = try #require(bytes.firstRange(of: Data("FLOWMARKER".utf8)))
        bytes[marker.lowerBound] = UInt8(ascii: "G")
        try bytes.write(to: binary)
        #expect {
            try validate(fixture)
        } throws: { error in
            if case ModuleFormatError.invalidSignature(path: "Contents/MacOS/Module.dylib", _) = error { true } else { false }
        }
    }

    @Test func rejectsAnUnsignedBinary() throws {
        let fixture = try ModuleFixture()
        try ModuleFixture.run("codesign", ["--remove-signature", fixture.url("Contents/MacOS/Module.dylib").path])
        #expect {
            try validate(fixture)
        } throws: { error in
            if case ModuleFormatError.invalidSignature(path: "Contents/MacOS/Module.dylib", _) = error { true } else { false }
        }
    }

    /// `Contents/Frameworks/libdep.dylib` with `installName`, and the module linked to it.
    private func fixture(dependency installName: String, at path: String = "Contents/Frameworks/libdep.dylib") throws -> ModuleFixture {
        let fixture = try ModuleFixture()
        try fixture.compile("int dep(void) { return 0; }", to: path, arguments: ["-install_name", installName])
        try fixture.compile(
            ModuleFixture.module(entryABI: 0, calling: "dep"), to: "Contents/MacOS/Module.dylib", arguments: [fixture.url(path).path]
        )
        return fixture
    }

    /// What `dwarfdump` reads: the binary's and the dependency's, not the resource's.
    @Test func imageUUIDsAreTheBinaryAndFrameworks() throws {
        let fixture = try fixture(dependency: "@loader_path/../Frameworks/libdep.dylib")
        try Data("not a dylib".utf8).write(to: fixture.url("Contents/Frameworks/README"))
        let uuids = try ["Contents/MacOS/Module.dylib", "Contents/Frameworks/libdep.dylib"].map { path in
            try #require(try ModuleFixture.uuid(of: fixture.url(path)))
        }
        #expect(try ModuleBundle(at: fixture.root).imageUUIDs() == Set(uuids))
    }

    @Test func acceptsADependencyInFrameworks() throws {
        try validate(fixture(dependency: "@loader_path/../Frameworks/libdep.dylib"))
    }

    @Test(arguments: [
        "@rpath/libdep.dylib", "@executable_path/../Frameworks/libdep.dylib", "/opt/homebrew/lib/libdep.dylib",
        "/usr/lib/../../opt/homebrew/lib/libdep.dylib", "/System/Volumes/Data/opt/homebrew/lib/libdep.dylib",
    ])
    func rejectsADependencyFlowCouldProvide(_ installName: String) {
        #expect(throws: ModuleFormatError.invalidDependency(path: "Contents/MacOS/Module.dylib", dependency: installName)) {
            try validate(fixture(dependency: installName))
        }
    }

    @Test func rejectsADependencyOutsideFrameworks() throws {
        let installName = "@loader_path/../Resources/libdep.dylib"
        let fixture = try fixture(dependency: installName, at: "Contents/Resources/libdep.dylib")
        #expect(throws: ModuleFormatError.invalidDependency(path: "Contents/MacOS/Module.dylib", dependency: installName)) {
            try validate(fixture)
        }
    }

    @Test func rejectsAMissingDependency() throws {
        let installName = "@loader_path/../Frameworks/libdep.dylib"
        let fixture = try fixture(dependency: installName)
        try FileManager.default.removeItem(at: fixture.url("Contents/Frameworks/libdep.dylib"))
        #expect(throws: ModuleFormatError.invalidDependency(path: "Contents/MacOS/Module.dylib", dependency: installName)) {
            try validate(fixture)
        }
    }

    @Test func checksTheDependenciesOfDependencies() throws {
        let fixture = try fixture(dependency: "@loader_path/../Frameworks/libdep.dylib")
        try fixture.compile("int base(void) { return 0; }", to: "Contents/Frameworks/libbase.dylib", arguments: ["-install_name", "@rpath/libbase.dylib"])
        try fixture.compile(
            "int base(void); int dep(void) { return base(); }",
            to: "Contents/Frameworks/libdep.dylib",
            arguments: ["-install_name", "@loader_path/../Frameworks/libdep.dylib", fixture.url("Contents/Frameworks/libbase.dylib").path]
        )
        #expect(throws: ModuleFormatError.invalidDependency(path: "Contents/Frameworks/libdep.dylib", dependency: "@rpath/libbase.dylib")) {
            try validate(fixture)
        }
    }

    @Test func rejectsADuplicateInstallName() throws {
        let installName = "@loader_path/../Frameworks/libdep.dylib"
        let fixture = try fixture(dependency: installName)
        // The linker refuses to link a dylib to one with its own install name, so rename it afterwards.
        let binary = fixture.url("Contents/MacOS/Module.dylib").path
        try ModuleFixture.run("install_name_tool", ["-id", installName, binary])
        try ModuleFixture.run("codesign", ["--force", "--sign", "-", binary])
        #expect(throws: ModuleFormatError.duplicateInstallName(installName)) { try validate(fixture) }
    }

    @Test func rejectsASymlinkOutside() throws {
        let fixture = try ModuleFixture()
        try FileManager.default.createSymbolicLink(atPath: fixture.url("Contents/Resources/escape").path, withDestinationPath: "/etc")
        #expect(throws: ModuleFormatError.unsafePath("Contents/Resources/escape")) { try validate(fixture) }
    }
}
