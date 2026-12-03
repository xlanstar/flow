@testable import FlowUI
import Foundation
import Testing

/// The About window's documents (PLAT-04), read from the repository root as from the app's `Licenses` folder.
struct AboutDocumentTests {
    private static let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../..").standardized

    @Test func readsLicenseAndNotices() async throws {
        let documents = await AboutDocument.load(from: Self.root)
        #expect(documents.map(\.kind) == [.license, .thirdPartyNotices])
        let license = try #require(documents.first)
        #expect(String(license.text.characters).contains("Apache License"))
        let notices = try #require(documents.last)
        let text = String(notices.text.characters)
        // Markdown: the link shows its text, line breaks stay.
        #expect(text.contains("Flow is licensed under Apache-2.0."))
        #expect(text.contains("## LGPL Compliance\n"))
        #expect(notices.text.runs.contains { $0.link != nil })
    }

    @Test func leavesOutMissingDocuments() async {
        let documents = await AboutDocument.load(from: URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString))
        #expect(documents.isEmpty)
    }
}
