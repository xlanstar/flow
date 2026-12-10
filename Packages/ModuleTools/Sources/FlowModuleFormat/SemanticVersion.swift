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
        // semver.org's grammar over ASCII bytes, by hand: a Regex compiles on every call, which listing modules at
        // launch did for each receipt and manifest.
        let bytes = text.utf8
        let plus = bytes.firstIndex(of: UInt8(ascii: "+"))
        let beforeBuild = bytes[..<(plus ?? bytes.endIndex)]
        let minus = beforeBuild.firstIndex(of: UInt8(ascii: "-"))
        let dot = UInt8(ascii: ".")
        let core = beforeBuild[..<(minus ?? beforeBuild.endIndex)].split(separator: dot, omittingEmptySubsequences: false)
        guard core.count == 3, let major = Self.number(core[0]), let minor = Self.number(core[1]), let patch = Self.number(core[2])
        else { return nil }
        var prerelease = ""
        if let minus {
            let identifiers = beforeBuild[bytes.index(after: minus)...]
            guard identifiers.split(separator: dot, omittingEmptySubsequences: false)
                .allSatisfy({ Self.isNumeric($0) || Self.isAlphanumeric($0) })
            else { return nil }
            prerelease = String(decoding: identifiers, as: UTF8.self)
        }
        var build = ""
        if let plus {
            let identifiers = bytes[bytes.index(after: plus)...]
            guard identifiers.split(separator: dot, omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0.allSatisfy(Self.isIdentifierByte) })
            else { return nil }
            build = String(decoding: identifiers, as: UTF8.self)
        }
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
        self.build = build
    }

    /// `0|[1-9][0-9]*` that fits in `Int`.
    private static func number(_ bytes: Substring.UTF8View) -> Int? {
        isNumeric(bytes) ? Int(Substring(bytes)) : nil
    }

    /// `0|[1-9][0-9]*`.
    private static func isNumeric(_ bytes: Substring.UTF8View) -> Bool {
        guard let first = bytes.first else { return false }
        return (first != UInt8(ascii: "0") || bytes.count == 1) && bytes.allSatisfy(isDigit)
    }

    /// `[0-9]*[A-Za-z-][0-9A-Za-z-]*`.
    private static func isAlphanumeric(_ bytes: Substring.UTF8View) -> Bool {
        bytes.allSatisfy(isIdentifierByte) && !bytes.allSatisfy(isDigit)
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    /// `[0-9A-Za-z-]`.
    static func isIdentifierByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "-"): true
        default: false
        }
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
