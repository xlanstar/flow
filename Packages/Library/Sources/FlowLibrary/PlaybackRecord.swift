import Foundation
import SwiftData

/// Versions of the store's schema; each change adds one and a stage to `LibraryMigrationPlan`.
enum LibrarySchemaV1: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static var models: [any PersistentModel.Type] { [PlaybackRecord.self] }

    /// One file's `PlaybackEntry`.
    @Model
    final class PlaybackRecord {
        #Unique<PlaybackRecord>([\.path])

        var path: String
        /// Seconds; `nil` once played to the end.
        var position: Double?
        var duration: Double?
        /// `StoredOverrides`; empty without overrides.
        var overrides: Data
        var lastPlayed: Date

        init(path: String, position: Double?, duration: Double?, overrides: Data, lastPlayed: Date) {
            self.path = path
            self.position = position
            self.duration = duration
            self.overrides = overrides
            self.lastPlayed = lastPlayed
        }
    }
}

typealias PlaybackRecord = LibrarySchemaV1.PlaybackRecord

enum LibraryMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [LibrarySchemaV1.self] }
    static var stages: [MigrationStage] { [] }
}
