@_spi(Benchmark) @testable import FlowMetal
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Metal
import Synchronization
import Testing

/// The samples of `buffer`'s plane `plane`, row by row, as the layout stores them (high-aligned samples unshifted).
func samples(of buffer: CVPixelBuffer, plane: Int, format: VideoPixelFormat) -> [Int] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let planar = CVPixelBufferIsPlanar(buffer)
    // swiftlint:disable:next force_unwrapping - A locked buffer always has a base address.
    let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, plane)! : CVPixelBufferGetBaseAddress(buffer)!
    let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) : CVPixelBufferGetBytesPerRow(buffer)
    let width = (planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer))
        * format.planeLayout.components(ofPlane: plane)
    let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
    var values: [Int] = []
    for y in 0..<height {
        for x in 0..<width {
            values.append(format.bytesPerSample == 1
                ? Int(base.load(fromByteOffset: y * stride + x, as: UInt8.self))
                : Int(base.load(fromByteOffset: y * stride + 2 * x, as: UInt16.self)))
        }
    }
    return values
}

/// Set once something happened, from any thread.
final class Flag: Sendable {
    let value = Atomic(false)
}

extension Metal4Tests {
    @Suite("Frame Graph segments", .requiresMetal4)
    struct FrameSegmentTests {
        static let size = PixelSize(width: 64, height: 32)

        static func spec(_ format: VideoPixelFormat) -> StreamSpec {
            StreamSpec(size: size, pixelFormat: format, color: .bt709, geometry: .identity, frameRate: FrameRate(24))
        }

        /// Frames of distinct samples across each plane, a new buffer each, from PTS 0 at 24 fps; interlaced, so outputs
        /// show they keep the input's fields.
        static func source(_ format: VideoPixelFormat, count: Int = 3) throws -> MockRootSource {
            let maximum = (1 << format.bitDepth) - 1
            let frames = try (0..<count).map { index in
                let buffer = try makePixelBuffer(format, range: .limited, size: size) { x, y in
                    YCbCr(y: (x * 7 + y * 3 + index) % maximum, cb: (x * 5 + index) % maximum, cr: (y * 11 + index) % maximum)
                }
                return makeFrame(buffer, color: .bt709, pts: Int64(index), generation: 2, fields: FrameFields(order: .topFieldFirst))
            }
            return MockRootSource(spec: spec(format), frames: frames)
        }

        static func runtime() throws -> Metal4DisplayRuntime {
            try Metal4DisplayRuntime(context: requireContext())
        }

        static func invert(_ id: String = "invert") throws -> InvertFilterNode {
            try InvertFilterNode(id: id, context: requireContext())
        }

        @Test("A segment's input is any layout its first node reads, and it holds no input frame past next()")
        func requirements() throws {
            let node = try Self.invert()
            let requirements = try Self.runtime().requirements(for: [node, Self.invert()])
            #expect(requirements == SegmentRequirements(pixelFormats: node.pixelFormats, heldInputFrames: 0))
            #expect(node.pixelFormats.contains(.nv12) && node.pixelFormats.contains(.p010))
            #expect(!node.pixelFormats.contains(.yuv420p10), "Low bits: 1 − x leaves the layout's codes")
        }

        @Test("One invert writes 1 − each sample into a buffer of the segment's pool, at the input's time", arguments: [
            VideoPixelFormat.nv12, .p010, .yuv420p, .gray,
        ])
        func invertsIntoItsPool(_ format: VideoPixelFormat) async throws {
            let source = try Self.source(format)
            let segment = try Self.runtime().makeSegment([Self.invert()], input: source, maxHeldFrames: 4)
            #expect(segment.spec == source.spec)
            let full = (1 << (format.bytesPerSample * 8)) - 1
            for input in source.frames {
                let output = try #require(try await segment.next())
                #expect(output.pixelBuffer !== input.pixelBuffer)
                #expect(CVPixelBufferGetIOSurface(output.pixelBuffer) != nil, "IOSurface-backed, for the display to sample in place")
                #expect(VideoPixelFormat(cvPixelFormat: CVPixelBufferGetPixelFormatType(output.pixelBuffer)) == format)
                #expect((output.pts, output.duration, output.generation) == (input.pts, input.duration, input.generation))
                #expect(output.color == input.color && output.geometry == input.geometry && output.fields == input.fields)
                for plane in 0..<format.planeLayout.planeCount {
                    let expected = samples(of: input.pixelBuffer, plane: plane, format: format).map { full - $0 }
                    #expect(samples(of: output.pixelBuffer, plane: plane, format: format) == expected, "Plane \(plane)")
                }
            }
            #expect(try await segment.next() == nil)
        }

        @Test("Two inverts in one segment, through a texture of the segment's own, are the identity", arguments: [
            VideoPixelFormat.nv12, .p010, .yuv420p, .gray,
        ])
        func nodesRunInOrder(_ format: VideoPixelFormat) async throws {
            let source = try Self.source(format)
            let segment = try Self.runtime().makeSegment([Self.invert("first"), Self.invert("second")], input: source, maxHeldFrames: 4)
            for input in source.frames {
                let output = try #require(try await segment.next())
                for plane in 0..<format.planeLayout.planeCount {
                    #expect(samples(of: output.pixelBuffer, plane: plane, format: format) == samples(of: input.pixelBuffer, plane: plane, format: format))
                }
            }
        }

        @Test("A segment holds at most maxHeldFrames outputs: next() waits until one is released, and reuses its buffer")
        func waitsForAnOutput() async throws {
            let source = try MockRootSource(spec: Self.spec(.nv12), count: 8)
            let segment = try Self.runtime().makeSegment([Self.invert()], input: source, maxHeldFrames: 2)
            var held = try [#require(try await segment.next()), #require(try await segment.next())]
            let surfaces = held.map { IOSurfaceGetID(CVPixelBufferGetIOSurface($0.pixelBuffer).unsafelyUnwrapped.takeUnretainedValue()) }
            let returned = Flag()
            let pending = Task {
                defer { returned.value.store(true, ordering: .relaxed) }
                return try await segment.next().map { IOSurfaceGetID(CVPixelBufferGetIOSurface($0.pixelBuffer).unsafelyUnwrapped.takeUnretainedValue()) }
            }
            try await Task.sleep(for: .milliseconds(50))
            let returnedEarly = returned.value.load(ordering: .relaxed)
            #expect(!returnedEarly)
            held.removeFirst()
            let reused = try #require(try await pending.value)
            #expect(surfaces.contains(reused))
            withExtendedLifetime(held) {}
        }

        @Test("makeSegment throws for a node not a Metal4FilterNode, and for an input layout its node does not read")
        func refusesWhatItCannotRun() throws {
            let runtime = try Self.runtime()
            #expect(throws: MetalError.unsupportedSegment("mock is not a Metal4FilterNode")) {
                try runtime.makeSegment([MockFilterNode("mock", runtime: Metal4DisplayRuntime.runtimeID)], input: Self.source(.nv12), maxHeldFrames: 1)
            }
            #expect(throws: MetalError.unsupportedSegment("invert does not read yuv420p10")) {
                try runtime.makeSegment([Self.invert()], input: Self.source(.yuv420p10), maxHeldFrames: 1)
            }
        }

        @Test("An input frame not of the input's spec fails the segment")
        func inputChangeThrows() async throws {
            let nv12 = try Self.source(.nv12, count: 1).frames
            let p010 = try Self.source(.p010, count: 1).frames
            let source = MockRootSource(spec: Self.spec(.nv12), frames: nv12 + p010)
            let segment = try Self.runtime().makeSegment([Self.invert()], input: source, maxHeldFrames: 2)
            _ = try await segment.next()
            await #expect(throws: MetalError.unsupportedSegment("input changed from nv12 64×32")) {
                try await segment.next()
            }
        }
    }
}
