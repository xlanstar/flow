import Foundation

/// Why an entry that is on has no effect, shown under its row of the Processing page.
struct NodeProblem: Equatable {
    var message: LocalizedStringResource
    /// What the engine reported, where `message` does not quote it; not translated.
    var detail: String?
}
