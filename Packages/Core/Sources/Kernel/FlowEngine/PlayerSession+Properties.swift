import FlowComponents
import FlowController
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI

// Read-only properties that describe the loaded media and what the player can open.
extension PlayerSession {
    /// `playback.schemes`: of the media sources registered now.
    func publishSchemes() {
        player.publish(.playbackSchemes, Set(store.mediaSourceFactories.flatMap(\.schemes)).sorted())
    }

    /// `render.scalers`, `render.tonemappers`, and `render.ditherers`: ids of the nodes at those hooks, in preference
    /// order.
    func publishNodeChoices() {
        player.publish(.renderScalers, nodeIDs(at: .scale))
        player.publish(.renderToneMappers, nodeIDs(at: .tonemap))
        player.publish(.renderDitherers, nodeIDs(at: .dither))
    }

    /// `render.node-types`: of the node types registered now, in preference order, with their modules and the files
    /// each `.file` parameter takes. Also for the composition root once a type's files change, e.g. after an import.
    public func publishNodeTypes() {
        let types = store.registrations((any NodeType).self).map { registration in
            let type = registration.value
            var files: [String: [String]] = [:]
            for parameter in type.parameters {
                if case .file = parameter.kind { files[parameter.name] = type.files(for: parameter.name) }
            }
            return PlayerNodeType(
                id: type.id, title: type.title, runtime: type.runtime.rawValue, module: registration.owner.id, graph: type.graph,
                parameters: type.parameters, files: files, isAddable: type.isAddable
            )
        }
        player.publish(.renderNodeTypes, types)
    }

    private func nodeIDs(at hook: Hook) -> [String] {
        store.renderNodes.filter { $0.descriptor.placement == .display(hook) }.map(\.descriptor.id)
    }

    /// `video.display-size`: from the track, not the display plan, so it is known before the first layout.
    func publishDisplaySize() {
        let rotation = Rotation(degrees: player.value(of: .videoRotate)) ?? .none
        let size = pipeline?.videoFormat.map { $0.geometry.rotated(by: rotation).displaySize(for: $0.size) }
        player.publish(.videoDisplaySize, size)
    }

    /// The loaded media's, but the position.
    func publishMediaProperties(_ pipeline: MediaPipeline) {
        player.publish(.playbackDuration, pipeline.duration)
        player.publish(.playbackSeekable, pipeline.isSeekable)
        player.publish(.subTrack, pipeline.subtitles.number)
        player.publish(.playbackTracks, pipeline.trackList)
    }

    /// No media: before a load opens `path`, after `stop` or a failure (`error`). Called with the media unloaded or
    /// detached, so `sub.track`'s observer finds no subtitles to switch.
    func resetMediaProperties(path: String?, error: PlayerError? = nil) {
        player.publish(.playbackPath, path)
        player.publish(.playbackError, error)
        player.publish(.playbackPosition, .zero)
        player.publish(.playbackDuration, nil)
        player.publish(.playbackSeekable, false)
        player.publish(.videoDisplaySize, nil)
        player.publish(.subTrack, nil)
        player.publish(.playbackTracks, [])
    }
}
