@testable import FlowModuleCLI
import FlowModuleFormat
import Foundation
import Synchronization
import Testing

/// A template's `build`, with what `verify` and the archive said of it then: later work may rebuild the project.
struct TemplateBuild {
    let project: URL
    let archive: URL
    let bundle: URL
    let binary: String
    /// The packed binary's bytes.
    let binaryData: Data
    /// The packed binary's symbols and UUID, and those `build` kept for crash reports.
    let symbols: Symbols
    let keptSymbols: Symbols
    let verifiedName: String
    let entries: [String]

    init(_ template: ModuleTemplate) throws {
        let (bundle, archive) = try PackageBuilder(packagePath: template.directory).build(output: nil)
        project = template.directory
        self.archive = archive
        self.bundle = bundle.url
        binary = bundle.binary.lastPathComponent
        binaryData = try Data(contentsOf: bundle.binary)
        symbols = try Symbols(of: bundle.binary)
        let dSYM = "\(bundle.manifest.id)-\(bundle.manifest.version).dSYM/Contents/Resources/DWARF/\(bundle.binary.lastPathComponent)"
        keptSymbols = try Symbols(of: archive.deletingLastPathComponent().appending(path: dSYM))
        verifiedName = try ModuleVerifier.verify(archive).name
        entries = try ModuleArchive.entries(of: archive).map(\.name)
    }
}

/// The SwiftPM templates, each written once for the suite and shared by the tests that build one: each new project
/// compiles FlowModuleSDK from source, which takes most of their time. Work on a project runs one at a time, as it changes
/// the project, the template as `init` writes it first.
final class TemplateProjects: Sendable {
    private struct Project {
        let template: ModuleTemplate
        let plain: Task<TemplateBuild, any Error>
        var last: Task<Void, Never>
    }

    @TaskLocal static var current: TemplateProjects?

    private let root = FileManager.default.temporaryDirectory.appending(path: "FlowModuleCLITests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let projects = Mutex<[ModuleTemplate.Language: Project]>([:])

    /// The template of `language` (`.swift` or `.c`) as `init` writes it, built, its tests passed.
    func plain(_ language: ModuleTemplate.Language) async throws -> TemplateBuild {
        try await projects.withLock { project(language, in: &$0).plain }.value
    }

    /// Runs `body` on the template of `language` once the work before it is done.
    func withTemplate<Result: Sendable>(
        _ language: ModuleTemplate.Language,
        _ body: @escaping @Sendable (ModuleTemplate) async throws -> Result
    ) async throws -> Result {
        try await projects.withLock { projects in
            var project = project(language, in: &projects)
            let previous = project.last
            let template = project.template
            let work = Task {
                await previous.value
                return try await body(template)
            }
            project.last = Task { _ = try? await work.value }
            projects[language] = project
            return work
        }.value
    }

    /// Runs the tests of `template`'s project, those named `filter` if given, with a scratch directory of their own: they
    /// run alongside `build`, which locks `.build`.
    func test(_ template: ModuleTemplate, filter: String? = nil) throws {
        let scratch = template.directory.deletingLastPathComponent().appending(path: "tests")
        try run(
            "/usr/bin/env",
            ["swift", "test", "--package-path", template.directory.path, "--scratch-path", scratch.path] + (filter.map { ["--filter", $0] } ?? [])
        )
    }

    /// Awaits the work on every project, then removes them, and the lock files SwiftPM left for them in the temporary
    /// directory, named after their path, e.g. `_private_var_…_T_FlowModuleCLITests-…_swift_hello-av1_.build.lock`.
    func remove() async {
        for work in projects.withLock({ $0.values.map(\.last) }) {
            await work.value
        }
        let temporary = FileManager.default.temporaryDirectory
        if let path = realpath(root.path, nil) {
            let prefix = String(cString: path).replacingOccurrences(of: "/", with: "_")
            free(path)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? [] where name.hasPrefix(prefix) {
                try? FileManager.default.removeItem(at: temporary.appending(path: name))
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    private func project(_ language: ModuleTemplate.Language, in projects: inout [ModuleTemplate.Language: Project]) -> Project {
        if let project = projects[language] { return project }
        let template = ModuleTemplate(
            directory: root.appending(path: "\(language)/hello-av1"), language: language, id: "com.example.template", sdk: checkout
        )
        let plain = Task {
            try template.write()
            async let built = TemplateBuild(template)
            async let tested: Void = test(template)
            return try await (built, tested).0
        }
        let project = Project(template: template, plain: plain, last: Task { _ = try? await plain.value })
        projects[language] = project
        return project
    }
}

/// Gives the suite's tests one `TemplateProjects`, removed after the last.
struct TemplateProjectsTrait: SuiteTrait, TestScoping {
    var isRecursive: Bool { false }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        let projects = TemplateProjects()
        do {
            try await TemplateProjects.$current.withValue(projects) { try await function() }
        } catch {
            await projects.remove()
            throw error
        }
        await projects.remove()
    }
}

extension Trait where Self == TemplateProjectsTrait {
    static var templateProjects: Self { Self() }
}

/// This checkout, whose SDK the templates use (`init --sdk`): their release is not reachable from tests.
let checkout = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../..").standardizedFileURL

/// The template of `language` in `directory`, named after it.
func writeTemplate(_ language: ModuleTemplate.Language, to directory: URL) throws -> ModuleTemplate {
    let template = ModuleTemplate(directory: directory, language: language, id: "com.example.template", sdk: checkout)
    try template.write()
    return template
}
