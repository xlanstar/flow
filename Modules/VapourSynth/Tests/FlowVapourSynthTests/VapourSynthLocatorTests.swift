@testable import FlowVapourSynth
import Darwin
import Foundation
import Testing

struct VapourSynthLocatorTests {
    @Test func reportsWhereItLookedWithoutAnInstall() throws {
        let locator = VapourSynthLocator(homebrewPrefix: "/nonexistent")
        #expect(throws: VapourSynthUnavailable.notInstalled(searched: [
            "/nonexistent/opt/vapoursynth/libexec/lib/python3.*/site-packages/vapoursynth/libvsscript.dylib",
            "/nonexistent/lib/python3.*/site-packages/vapoursynth/libvsscript.dylib",
        ])) { try locator.locate() }
    }

    @Test func reportsAMissingLibraryAtTheSetPath() {
        let locator = VapourSynthLocator(libraryPath: "/nonexistent/libvsscript.dylib")
        #expect(throws: VapourSynthUnavailable.notInstalled(searched: ["/nonexistent/libvsscript.dylib"])) { try locator.locate() }
    }

    @Test func findsThePythonOfTheSitePackages() {
        #expect(VapourSynthLocator.python(for: "/opt/homebrew/Cellar/vapoursynth/82/libexec/lib/python3.15/site-packages/vapoursynth/libvsscript.dylib")
            == "/opt/homebrew/Cellar/vapoursynth/82/libexec/bin/python3.15")
        #expect(VapourSynthLocator.python(for: "/usr/local/lib/libvsscript.dylib") == nil)
    }

    @Test func readsTheConfigurationAsVSScriptDoes() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vapoursynth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var status = stat()
        stat("/bin/sh", &status)
        let installation = VapourSynthInstallation(library: "/x/libvsscript.dylib", python: "/bin/sh")
        let locator = VapourSynthLocator(configurationDirectory: directory.path(percentEncoded: false))
        let toml = directory.appending(path: "vapoursynth.toml")

        #expect(!locator.isConfigured(installation))
        try #"""
        "/other/libvsscript.dylib" = ["/bin/sh","/bin/sh","\#(status.st_mtimespec.tv_sec)"]
        "/x/libvsscript.dylib" = ["/bin/sh","/bin/sh","\#(status.st_mtimespec.tv_sec)"]
        """#.write(to: toml, atomically: true, encoding: .utf8)
        #expect(locator.isConfigured(installation))
        // The interpreter changed since `vapoursynth config`, so VSScript would not use the entry.
        try #"""
        "/x/libvsscript.dylib" = ["/bin/sh","/bin/sh","1"]
        """#.write(to: toml, atomically: true, encoding: .utf8)
        #expect(!locator.isConfigured(installation))
    }

    @Test func readsTheReleaseAndPythonVersionWithoutLoading() throws {
        let sitePackages = FileManager.default.temporaryDirectory.appending(path: "site-packages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sitePackages) }
        try FileManager.default.createDirectory(at: sitePackages.appending(path: "vapoursynth-82.dist-info"), withIntermediateDirectories: true)
        let library = sitePackages.appending(path: "vapoursynth/libvsscript.dylib").path(percentEncoded: false)
        #expect(VapourSynthLocator.release(of: library) == "82")
        #expect(VapourSynthLocator.release(of: "/nonexistent/vapoursynth/libvsscript.dylib") == nil)
        #expect(VapourSynthInstallation(library: library, python: "/brew/bin/python3.15").pythonVersion == "3.15")
    }
}
