@testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Testing

/// docs/architecture/player-api.md#errors: a read failing mid-stream keeps the source's description in the app's language,
/// as a dropped network connection's.
struct SourceErrorTests {
    @Test func sourceErrorsKeepTheirLocalizedDescription() throws {
        struct ConnectionLost: LocalizedError {
            var errorDescription: String? { "The network connection was lost." }
        }
        struct Dropping: MediaSource {
            let base: MemorySource
            var url: URL { base.url }
            var isSeekable: Bool { true }
            var length: Int64? { base.length }
            func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
                guard offset < (base.length ?? 0) / 2 else { throw ConnectionLost() }
                return try base.read(into: buffer, at: offset)
            }
        }
        let demuxer = try FFmpegDemuxerFactory().make(Dropping(base: Fixture.h264AAC.source()), opener: NoMediaOpener())
        demuxer.setEnabledTracks(Set(demuxer.tracks.map(\.index)))
        let error = #expect(throws: FFmpegError.self) { while try demuxer.readPacket() != nil {} }
        #expect(error?.errorDescription == "The network connection was lost.")
    }
}
