import Testing

struct Timeout: Error {}

/// Polls `condition` until it holds; records an issue and throws after `timeout`.
func eventually(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("Condition not met within \(timeout)")
            throw Timeout()
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}
