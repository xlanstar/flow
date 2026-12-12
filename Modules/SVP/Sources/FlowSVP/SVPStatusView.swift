import SwiftUI

/// SVP Manager's socket in the settings page.
enum SVPSocket: Equatable {
    case opening
    case open(path: String)
    /// Other players use every path SVP Manager looks for.
    case taken
}

/// The settings page's section: where SVP Manager finds Flow.
struct SVPStatusView: View {
    /// `nil` while VapourSynth's node type is not offered.
    let socket: SVPSocket?

    var body: some View {
        Section {
            LabeledContent {
                switch socket {
                case nil: Text("Needs VapourSynth, with its module turned on.", bundle: #bundle)
                case .opening: ProgressView().controlSize(.small)
                case .open(let path): Text(verbatim: path).textSelection(.enabled)
                case .taken: Text("Other players use every socket SVP Manager looks for.", bundle: #bundle)
                }
            } label: {
                Text(verbatim: "SVP Manager")
            }
        } header: {
            Text(verbatim: "SVP")
        } footer: {
            Text(
                "While SVP Manager runs, it interpolates frames of the video Flow plays, as it does in mpv. Choose its profiles in SVP Manager.",
                bundle: #bundle
            )
            .foregroundStyle(.secondary)
        }
    }
}
