public import FlowMedia
public import FlowPlayerAPI

// Seek bar semantics (docs/architecture/engine.md#state-machine-and-seeking): `.keyframe` previews while dragging, one `.exact` seek on release.
extension PlayerModel {
    /// Seek bar range in seconds; never empty, so the slider stays valid without media.
    public var seekBarRange: ClosedRange<Double> {
        0...max(duration?.seconds ?? 0, PlayerDesign.minimumSeekRange)
    }

    /// Seek bar binding: while dragging, writes preview; otherwise (keyboard, VoiceOver) each write seeks exactly.
    public var seekBarValue: Double {
        get { shownPosition.seconds }
        set { scrub(to: MediaTime(seconds: newValue)) }
    }

    /// Media time under the pointer at `location` points along a seek bar `width` wide; `nil` without a duration or in
    /// unseekable media. Whole points, so moving within one asks for no new thumbnail.
    public func seekTime(at location: Double, width: Double) -> MediaTime? {
        let inset = PlayerDesign.seekBarTrackInset
        guard isSeekable, let duration, duration > .zero, width > 2 * inset else { return nil }
        let fraction = min(max((location.rounded() - inset) / (width - 2 * inset), 0), 1)
        return MediaTime(seconds: duration.seconds * fraction)
    }

    /// `window.thumbnails`.
    public var showsThumbnails: Bool { player.value(of: .windowThumbnails) }

    /// The seek bar thumbnail at `time`, at most `PlayerDesign.thumbnailSize` points on a display of `scale`; `nil` when
    /// off, without video, or when a newer request replaced it (docs/architecture/engine.md#thumbnails).
    public func thumbnail(at time: MediaTime, scale: Double) async -> VideoThumbnail? {
        guard showsThumbnails else { return nil }
        let side = Int((PlayerDesign.thumbnailSize * scale).rounded())
        return try? await player.thumbnail(at: time, maxSize: PixelSize(width: side, height: side))
    }

    /// `Slider(onEditingChanged:)`: `true` when a drag starts, `false` when it ends.
    public func setScrubbing(_ editing: Bool) {
        if editing {
            isScrubbing = true
            scrubSerial += 1
            noteActivity()
        } else if isScrubbing {
            isScrubbing = false
            commitScrub()
        }
    }

    func scrub(to time: MediaTime) {
        guard hasMedia else { return }
        let target = clamped(time)
        scrubPosition = target
        if isScrubbing {
            requestPreview(target)
        } else {
            commitScrub()
        }
    }

    /// Exact seek to the scrub position; the override stays until the engine publishes the new position.
    private func commitScrub() {
        queuedPreview = nil
        guard let target = scrubPosition else { return }
        scrubSerial += 1
        let serial = scrubSerial
        Task {
            await execute(.seek, SeekRequest(to: target, mode: .exact))
            if serial == scrubSerial, !isScrubbing { scrubPosition = nil }
        }
    }

    private func requestPreview(_ target: MediaTime) {
        guard !previewInFlight else {
            queuedPreview = target
            return
        }
        previewInFlight = true
        Task { await execute(.seek, SeekRequest(to: target, mode: .keyframe)) }
    }

    /// A seek finished (`playbackRestart`); send the newest queued preview, if still dragging.
    func previewDidFinish() {
        previewInFlight = false
        guard isScrubbing, let next = queuedPreview else { return }
        queuedPreview = nil
        requestPreview(next)
    }

    func resetScrub() {
        isScrubbing = false
        scrubPosition = nil
        previewInFlight = false
        queuedPreview = nil
        scrubSerial += 1
    }
}
