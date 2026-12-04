@testable import FlowUI
import Foundation
import Testing

struct RecentFileSelectionTests {
    private let first = URL(filePath: "/a.mkv")
    private let second = URL(filePath: "/b.mkv")
    private let third = URL(filePath: "/c.mkv")

    @Test func downSelectsTheFirstRowWithoutASelectionAndStopsAtTheLast() {
        let rows = [first, second, third]
        #expect(RecentFileSelection.next(after: nil, in: rows) == first)
        #expect(RecentFileSelection.next(after: first, in: rows) == second)
        #expect(RecentFileSelection.next(after: third, in: rows) == third)
        #expect(RecentFileSelection.next(after: nil, in: []) == nil)
    }

    @Test func upSelectsTheLastRowWithoutASelectionAndStopsAtTheFirst() {
        let rows = [first, second, third]
        #expect(RecentFileSelection.previous(before: nil, in: rows) == third)
        #expect(RecentFileSelection.previous(before: third, in: rows) == second)
        #expect(RecentFileSelection.previous(before: first, in: rows) == first)
        #expect(RecentFileSelection.previous(before: nil, in: []) == nil)
    }

    @Test func aRemovedSelectionMovesToTheRowAfterIt() {
        #expect(RecentFileSelection.kept(second, from: [first, second, third], to: [first, third]) == third)
        // Rows after it removed together, such as first reload, are skipped.
        #expect(RecentFileSelection.kept(first, from: [first, second, third], to: [third]) == third)
    }

    @Test func noRowIsSelectedOnceTheRowsRunOut() {
        #expect(RecentFileSelection.kept(third, from: [first, second, third], to: [first, second]) == nil)
        #expect(RecentFileSelection.kept(first, from: [first], to: []) == nil)
    }

    @Test func aSelectionStillListedStays() {
        #expect(RecentFileSelection.kept(second, from: [first, second, third], to: [second, third]) == second)
        #expect(RecentFileSelection.kept(nil, from: [first, second], to: [second]) == nil)
    }
}
