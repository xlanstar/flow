import FlowComponents
import FlowController
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import os

// docs/architecture/modules.md#啟用與停用: the loaded media follows the registered components.
extension PlayerSession {
    /// A registration, revocation, or preference change: queues a reselection in the loaded pipeline's
    /// `PipelineCommandQueue`, one for the changes made until it runs. A load in progress checks the store when it ends.
    func componentsChanged() {
        // The node types or Frame runtimes may have changed.
        frameNodesChanged()
        guard let pipeline, let ticket = loads.loadedTicket, loads.isCurrent(ticket), pendingReselection !== pipeline else { return }
        pendingReselection = pipeline
        pipeline.commands.enqueue { [weak self] in await self?.reselect(pipeline, from: ticket) }
    }

    /// Makes each component of the media what a load would choose now, skipping those that failed for it: opens the
    /// media again if the media source or demuxer would differ, pairs the display again, replaces the video decoder and
    /// the audio output or decoder, and plays the subtitle track again. A kind no longer provided drops its track or
    /// feature as at load; playback fails if the media cannot go on.
    private func reselect(_ pipeline: MediaPipeline, from ticket: LoadCoordinator.Ticket) async {
        if pendingReselection === pipeline { pendingReselection = nil }
        guard isLoaded(pipeline, ticket), await !reopen(pipeline, ticket: ticket), isLoaded(pipeline, ticket) else { return }
        do {
            let route = try await unbindForOtherRoute(pipeline)
            guard isLoaded(pipeline, ticket) else { return }
            // Paired again, the frame on screen is the new loop's to show: decode again from the position.
            try await eventPolicy.reselect(pipeline, restarting: route != nil)
            guard isLoaded(pipeline, ticket) else { return }
            // Before binding: a new runtime without `overlay` never gets the overlays of the track playing.
            await reselectSubtitles(pipeline)
            guard isLoaded(pipeline, ticket) else { return }
            if let route {
                try await bind(pipeline, route: route, ticket: ticket)
            } else {
                updateDisplayNodes()
            }
        } catch {
            guard isLoaded(pipeline, ticket) else { return }
            let media = detachMedia()
            fail(error)
            await Self.release(media)
        }
    }

    func isLoaded(_ pipeline: MediaPipeline, _ ticket: LoadCoordinator.Ticket) -> Bool {
        !isShutDown && loads.isCurrent(ticket) && pipeline === self.pipeline
    }

    // MARK: Media source and demuxer

    /// Without a way to replace them in place, opens the media again if the media sources or demuxers that could open it
    /// changed, and loads it again from the position if that chose others (`load(_:reopening:)`); ended, from the start,
    /// as `play` would. Returns `true` if it loaded again, the media went, or the store changed meanwhile: playback fails
    /// if what opened the media is gone and it cannot open again.
    private func reopen(_ pipeline: MediaPipeline, ticket: LoadCoordinator.Ticket) async -> Bool {
        let url = pipeline.url
        let revision = store.revision
        let mediaSources = store.mediaSourceFactories
        let demuxers = store.demuxerFactories
        let candidates = OpenCandidates(url, mediaSources: mediaSources, demuxers: demuxers, opened: pipeline.components)
        guard candidates != pipeline.openCandidates else { return false }
        let cancellation = MediaCancellation()
        reopenCancellation = cancellation
        // Opened, the media is the load's to cancel, or released here.
        func settle() {
            cancellation.disarm()
            if reopenCancellation === cancellation { reopenCancellation = nil }
        }
        let opened: OpenedMedia
        do {
            opened = try await MediaPipelineBuilder.open(url, mediaSources: mediaSources, demuxers: demuxers, cancellation: cancellation)
        } catch {
            settle()
            // A change meanwhile queued another reselection, which opens again with the factories registered then.
            guard isLoaded(pipeline, ticket), store.revision == revision else { return true }
            let current = pipeline.components
            if let source = current.mediaSource, let demuxer = current.demuxer,
               candidates.mediaSources.contains(source), candidates.demuxers.contains(demuxer) {
                FlowLog.engine.failure(.default, "media not opened again", error)
                pipeline.openCandidates = candidates
                return false
            }
            let media = detachMedia()
            fail(error)
            await Self.release(media)
            return true
        }
        settle()
        guard isLoaded(pipeline, ticket), store.revision == revision else { return true }
        let current = pipeline.components
        guard opened.components.mediaSource != current.mediaSource || opened.components.demuxer != current.demuxer else {
            pipeline.openCandidates = candidates
            return false
        }
        let source = opened.components.mediaSource ?? ""
        let demuxer = opened.components.demuxer ?? ""
        FlowLog.engine.publish(.default, "opening \(url.lastPathComponent) again: \(source), \(demuxer)")
        let start = state == .ended ? .zero : seekTarget ?? pipeline.position
        let request = LoadRequest(url, paused: player.value(of: .playbackPaused), start: start)
        // A failure is handled by the load; a newer load or a stop supersedes it.
        try? await load(request, reopening: opened)
        return true
    }

    // MARK: Display

    /// docs/architecture/rendering.md#runtime-介面: if a load now would make another presenter or pair another runtime,
    /// unbinds the video and prepares that route, and has the video track fit its runtime. Returns the route to bind the
    /// video to; `nil` if the display stays or there is no video.
    /// - Throws: `displayFailed` if no presenter and runtime pair.
    private func unbindForOtherRoute(_ pipeline: MediaPipeline) async throws -> DisplayRoute? {
        guard display.prefersOtherRoute(factories: store.presenterFactories, runtimes: store.displayRuntimes) else { return nil }
        let old = binding
        binding = nil
        // Before `prepare`, which may release the presenter the binding draws to.
        await old?.unbind()
        let route: DisplayRoute?
        do {
            route = try display.prepare(factories: store.presenterFactories, runtimes: store.displayRuntimes)
        } catch {
            throw PlayerError(error, fallback: .displayFailed)
        }
        guard let route, let video = pipeline.video else { return nil }
        video.setDisplay(Self.acceptedPixelFormats(display: route.runtime), framesInFlight: route.runtime.maxFramesInFlight)
        return route
    }

    /// The same route: has the binding compile with the nodes registered now (docs/architecture/rendering.md#hook-points).
    private func updateDisplayNodes() {
        guard let binding else { return }
        let nodes = store.renderNodes
        guard binding.setNodes(nodes, options: DisplayOptions(player, nodes: nodes)) else { return }
        observeNodeProperties()
    }

    /// Binds the video, if any, to `route`, like a load.
    private func bind(_ pipeline: MediaPipeline, route: DisplayRoute, ticket: LoadCoordinator.Ticket) async throws {
        guard let video = pipeline.videoStream else { return }
        // Not `bindDisplay`: the load's phases are over.
        let nodes = store.renderNodes
        let made: DisplayBinding
        do {
            made = try await display.bind(
                video, route: route, nodes: nodes, options: DisplayOptions(player, nodes: nodes), pacing: PacingOptions(player)
            ) { isLoaded(pipeline, ticket) }
        } catch is CancellationError {
            return
        } catch {
            throw PlayerError(error, fallback: .displayFailed)
        }
        guard isLoaded(pipeline, ticket) else {
            await made.unbind()
            return
        }
        binding = made
        // Bound as for a load, whose restart may be over.
        made.setRestarting(state == .seeking)
        applyPacing()
        // Target changes while binding found no binding.
        recompileDisplay()
    }
}
