import FlowShaderABI
import Foundation

/// The Shader ABI headers (`Shaders/Include/Flow/`) as text, for MSL compiled at run time, which cannot `#include` them
/// (docs/architecture/modules.md#metal).
public enum Metal4ShaderABI {
    /// `FLOW_SHADER_ABI_MAJOR`: a user shader's `//!FLOW <major>` names it or the one before.
    public static let major = Int(FLOW_SHADER_ABI_MAJOR)

    /// `FlowShader.h` and `Color.h` with what they include inlined once, in order; source to put before MSL that uses
    /// the ABI (`FlowFrameInfo`, `flow::linearize`, ...); `nil` if the bundle lacks them.
    public static func header() -> String? {
        var included: Set<String> = []
        return try? inline("Color.h", included: &included)
    }

    private struct Missing: Error {}

    /// `name`'s text with its `#include "…"` of other ABI headers replaced by theirs, each header once.
    private static func inline(_ name: String, included: inout Set<String>) throws(Missing) -> String {
        guard included.insert(name).inserted else { return "" }
        guard let url = Bundle.module.url(forResource: name, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { throw Missing() }
        var lines: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Main-file source, where `#pragma once` would only warn.
            if trimmed == "#pragma once" { continue }
            if trimmed.hasPrefix("#include \""), let path = trimmed.split(separator: "\"").dropFirst().first {
                // `Flow/FlowShader.h` and `ShaderABI.h` alike: every ABI header is in one directory.
                try lines.append(inline(String(path.split(separator: "/").last ?? path), included: &included))
            } else {
                lines.append(String(line))
            }
        }
        return lines.joined(separator: "\n")
    }
}
