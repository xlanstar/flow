/// A Semantic Versioning 2.0.0 version, e.g. `1.4.0-beta.2+exp.sha.5114f85`.
public struct SemanticVersion: Sendable, Equatable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int
    /// Dot-separated identifiers after `-`; empty for a release.
    public var prerelease: String
    /// Dot-separated identifiers after `+`; empty if none.
    public var build: String

    /// `nil` unless `text` is a strict SemVer version: no `v` prefix, leading zeros, or missing parts.
    public init?(_ text: String) {
        // semver.org's pattern, with [0-9] for \d, which matches any Unicode digit in Swift.
        let pattern = #/
            (0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)
            (?:-((?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*))?
            (?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?
        /#
        guard let match = text.wholeMatch(of: pattern),
              let major = Int(match.output.1), let minor = Int(match.output.2), let patch = Int(match.output.3)
        else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
        prerelease = match.output.4.map(String.init) ?? ""
        build = match.output.5.map(String.init) ?? ""
    }

    /// Has lower precedence than `other`, as SemVer orders versions: a prerelease before its release, and build
    /// metadata ignored.
    public func precedes(_ other: SemanticVersion) -> Bool {
        if (major, minor, patch) != (other.major, other.minor, other.patch) {
            return (major, minor, patch) < (other.major, other.minor, other.patch)
        }
        guard !prerelease.isEmpty else { return false }
        guard !other.prerelease.isEmpty else { return true }
        // Numeric identifiers compare as numbers, below alphanumeric ones; then the shorter list first.
        for (mine, theirs) in zip(prerelease.split(separator: "."), other.prerelease.split(separator: ".")) where mine != theirs {
            switch (Int(mine), Int(theirs)) {
            case (let mine?, let theirs?): return mine < theirs
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return mine < theirs
            }
        }
        return prerelease.split(separator: ".").count < other.prerelease.split(separator: ".").count
    }

    public var description: String {
        var text = "\(major).\(minor).\(patch)"
        if !prerelease.isEmpty { text += "-\(prerelease)" }
        if !build.isEmpty { text += "+\(build)" }
        return text
    }
}
