import FlowMedia
import FlowPlayerAPI

/// Thumbnails of one media at one size and rotation, by keyframe, within a byte limit; least recently used go first.
///
/// Arrays, not dictionaries: a few dozen entries scan fast, and each specialized `Dictionary` or `Set` adds kilobytes
/// to the binary (docs/benchmark.md#binary-size).
struct ThumbnailCache {
    struct Key: Equatable {
        var size: PixelSize
        var rotation: Rotation
    }

    private struct Entry {
        var thumbnail: VideoThumbnail
        var byteCount: Int
        var lastUse: Int
    }

    /// A request time and the keyframe shown for it, so a repeated position reads nothing.
    private struct Request {
        var time: MediaTime
        var keyframe: MediaTime
    }

    let byteLimit: Int
    private(set) var key: Key?
    private(set) var byteCount = 0
    private var entries: [Entry] = []
    private var requests: [Request] = []
    private var useCount = 0

    /// Bounds `requests`; past it they start over.
    static let requestLimit = 1024

    init(byteLimit: Int) {
        self.byteLimit = byteLimit
    }

    var keyframes: [MediaTime] { entries.map(\.thumbnail.time) }
    var count: Int { entries.count }

    /// Empties the cache unless it holds thumbnails for `key`.
    mutating func use(_ key: Key) {
        guard key != self.key else { return }
        removeAll()
        self.key = key
    }

    mutating func removeAll() {
        entries = []
        requests = []
        byteCount = 0
        key = nil
    }

    /// The thumbnail shown before for a request at `time`.
    mutating func thumbnail(requestedAt time: MediaTime) -> VideoThumbnail? {
        guard let request = requests.first(where: { $0.time == time }) else { return nil }
        return thumbnail(keyframe: request.keyframe, requestedAt: time)
    }

    /// The cached thumbnail of `keyframe`, remembered for requests at `time`.
    mutating func thumbnail(keyframe: MediaTime, requestedAt time: MediaTime) -> VideoThumbnail? {
        guard let index = entries.firstIndex(where: { $0.thumbnail.time == keyframe }) else { return nil }
        useCount += 1
        entries[index].lastUse = useCount
        remember(time, keyframe)
        return entries[index].thumbnail
    }

    /// Adds `thumbnail` for requests at `time`, evicting the least recently used beyond the byte limit (always keeping
    /// the newest).
    mutating func insert(_ thumbnail: VideoThumbnail, byteCount: Int, requestedAt time: MediaTime) {
        useCount += 1
        if let index = entries.firstIndex(where: { $0.thumbnail.time == thumbnail.time }) {
            self.byteCount -= entries.remove(at: index).byteCount
        }
        entries.append(Entry(thumbnail: thumbnail, byteCount: byteCount, lastUse: useCount))
        self.byteCount += byteCount
        remember(time, thumbnail.time)
        while self.byteCount > byteLimit, entries.count > 1 {
            var oldest = 0
            for index in entries.indices where entries[index].lastUse < entries[oldest].lastUse {
                oldest = index
            }
            let removed = entries.remove(at: oldest)
            self.byteCount -= removed.byteCount
            requests.removeAll { $0.keyframe == removed.thumbnail.time }
        }
    }

    private mutating func remember(_ time: MediaTime, _ keyframe: MediaTime) {
        guard !requests.contains(where: { $0.time == time }) else { return }
        if requests.count >= Self.requestLimit { requests = [] }
        requests.append(Request(time: time, keyframe: keyframe))
    }
}
