import FlowPlayerAPI
import SwiftUI

/// Off and each subtitle track, checking `sub.track`: inline at the start of the Subtitles menu, a pop-up menu in the
/// adjustments panel.
struct SubtitleTrackPicker: View {
    @Bindable var model: PlayerModel
    @Environment(\.locale) private var locale

    var body: some View {
        let tracks = model.subtitleTracks
        Picker(selection: $model.subtitleTrack) {
            Text("Off", bundle: #bundle).tag(Int?.none)
            ForEach(tracks, id: \.number) { track in
                Text(TrackTitles.title(of: track, among: tracks, locale: locale)).tag(Int?.some(track.number))
            }
        } label: {
            Text("Subtitle Track", bundle: #bundle)
        }
        .disabled(!model.offersSubtitles)
    }
}
