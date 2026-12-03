import Foundation

/// Command line: `--key value` options (lists comma-separated) and `--flag`s.
struct Options {
    static let flags: Set = [
        "fullscreen", "attributes", "chromeless", "no-buttons", "hide-titlebar", "swiftui", "material", "transparent",
        "pool", "link-thread", "paced", "late-window", "no-backdrop",
    ]

    private var values: [String: String] = [:]
    private var set: Set<String> = []

    init(_ arguments: ArraySlice<String>) throws {
        var arguments = arguments
        while let argument = arguments.popFirst() {
            guard argument.hasPrefix("--") else { throw ProbeError("unexpected \(argument)") }
            let key = String(argument.dropFirst(2))
            if Self.flags.contains(key) {
                set.insert(key)
            } else if let value = arguments.popFirst() {
                values[key] = value
            } else {
                throw ProbeError("\(argument) needs a value")
            }
        }
    }

    subscript(_ key: String) -> String? { values[key] }

    func has(_ flag: String) -> Bool { set.contains(flag) }

    func list(_ key: String, _ fallback: String) -> [String] {
        (values[key] ?? fallback).split(separator: ",").map(String.init)
    }

    func number(_ key: String, _ fallback: Double) -> Double {
        values[key].flatMap(Double.init) ?? fallback
    }

    static func size(_ string: String) -> CGSize? {
        let parts = string.split(separator: "x").compactMap { Double($0) }
        return parts.count == 2 ? CGSize(width: parts[0], height: parts[1]) : nil
    }

    var window: WindowStyle {
        WindowStyle(
            chromeless: has("chromeless"),
            buttons: !has("no-buttons"),
            titlebarHidden: has("hide-titlebar"),
            swiftUI: has("swiftui"),
            material: has("material"),
            transparent: has("transparent")
        )
    }
}
