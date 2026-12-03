import SwiftUI

/// Whether VapourSynth was found: its release, Python, and library, or why not and how to install it.
struct VapourSynthStatusView: View {
    let availability: VapourSynthAvailability

    var body: some View {
        switch availability {
        case .locating:
            LabeledContent {
                ProgressView()
                    .controlSize(.small)
            } label: {
                Text("Looking for VapourSynth…", bundle: #bundle)
            }
        case .found(let installation):
            Label {
                VStack(alignment: .leading) {
                    if let release = installation.release {
                        Text("VapourSynth R\(release) with Python \(installation.pythonVersion)", bundle: #bundle)
                    } else {
                        Text("VapourSynth with Python \(installation.pythonVersion)", bundle: #bundle)
                    }
                    Text(verbatim: installation.library)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        case .unavailable(let reason):
            Label {
                VStack(alignment: .leading) {
                    if case .notInstalled = reason {
                        Text("VapourSynth isn’t installed.", bundle: #bundle)
                    } else {
                        Text("VapourSynth can’t be used.", bundle: #bundle)
                    }
                    // English detail, as logged.
                    Text(verbatim: reason.description)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if reason.needsInstall {
                        Text("Install it with Homebrew: \(Text(verbatim: "brew install vapoursynth").monospaced())", bundle: #bundle)
                            .textSelection(.enabled)
                    }
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
            }
        }
    }
}

extension VapourSynthUnavailable {
    /// Installing the formula fixes it: no VapourSynth, or no Python for it.
    var needsInstall: Bool {
        switch self {
        case .notInstalled, .pythonNotFound: true
        default: false
        }
    }
}
