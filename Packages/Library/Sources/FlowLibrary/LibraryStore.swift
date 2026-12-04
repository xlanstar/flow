import FlowMedia
import FlowPlayerAPI
import Foundation
import SwiftData

/// The SwiftData store of `PlaybackEntry`s, one record per path; its context runs off the main actor.
@ModelActor
actor LibraryStore {
    /// `~/Library/Application Support/dev.lanstar.flow/Library.store` (docs/settings.md#保存位置): not Caches, which the
    /// system may purge, nor the settings folder, which is for hand-written files. SwiftData's default would be the
    /// `default.store` every unsandboxed app shares.
    static let defaultURL = URL.applicationSupportDirectory.appending(path: "dev.lanstar.flow/Library.store")

    /// Opens or creates the store at `url`, `nil` in memory. Disk I/O: never on the main actor.
    nonisolated static func open(at url: URL?) throws -> LibraryStore {
        let configuration: ModelConfiguration
        if let url {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            configuration = ModelConfiguration(url: url)
        } else {
            configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        }
        let container = try ModelContainer(
            for: Schema(versionedSchema: LibrarySchemaV1.self),
            migrationPlan: LibraryMigrationPlan.self,
            configurations: configuration
        )
        return LibraryStore(modelContainer: container)
    }

    func entry(for path: String) throws -> PlaybackEntry? {
        try record(for: path).map(PlaybackEntry.init)
    }

    /// Changes one part of the record of `path`, made if missing, and marks it played at `date`. Parts change apart, so
    /// a position saved before the overrides are read cannot drop them.
    func update(_ path: String, at date: Date = .now, _ change: PlaybackChange) throws {
        let record = try record(for: path) ?? {
            let record = PlaybackRecord(path: path, position: nil, duration: nil, overrides: Data(), lastPlayed: date)
            modelContext.insert(record)
            return record
        }()
        switch change {
        case .position(let position, let duration):
            record.position = position?.seconds
            record.duration = duration?.seconds
        case .overrides(let overrides):
            record.overrides = try StoredOverrides.encode(overrides)
        }
        record.lastPlayed = date
        try modelContext.save()
    }

    /// The `limit` entries played last, newest first.
    func recent(limit: Int) throws -> [PlaybackEntry] {
        var descriptor = FetchDescriptor<PlaybackRecord>(sortBy: [SortDescriptor(\.lastPlayed, order: .reverse)])
        descriptor.fetchLimit = limit
        return try modelContext.fetch(descriptor).map(PlaybackEntry.init)
    }

    /// `path`, or every entry if `nil`.
    func delete(_ path: String?) throws {
        if let path {
            guard let record = try record(for: path) else { return }
            modelContext.delete(record)
        } else {
            try modelContext.delete(model: PlaybackRecord.self)
        }
        try modelContext.save()
    }

    private func record(for path: String) throws -> PlaybackRecord? {
        var descriptor = FetchDescriptor<PlaybackRecord>(predicate: #Predicate { $0.path == path })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }
}

/// A part of a `PlaybackEntry` to save.
enum PlaybackChange {
    /// `nil` position: played to the end.
    case position(MediaTime?, duration: MediaTime?)
    case overrides([String: PropertyValue])
}

extension PlaybackEntry {
    init(_ record: PlaybackRecord) {
        self.init(
            path: record.path,
            position: record.position.map { MediaTime(seconds: $0) },
            duration: record.duration.map { MediaTime(seconds: $0) },
            overrides: StoredOverrides.decode(record.overrides),
            lastPlayed: record.lastPlayed
        )
    }
}
