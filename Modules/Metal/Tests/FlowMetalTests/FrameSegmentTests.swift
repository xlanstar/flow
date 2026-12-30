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

        static func blend(_ rate: FrameRate?) throws -> BlendFilterNode {
            try BlendFilterNode(id: "blend", frameRate: rate, context: requireContext())
        }

        static func segment(_ nodes: [any RenderNode], _ source: any FrameSource, maxHeldFrames: Int = 80) throws -> Metal4FrameSegment {
            try Metal4FrameSegment.make(nodes, input: source, maxHeldFrames: maxHeldFrames, device: requireContext().device)
        }

        static func drain(_ segment: any FrameSource) async throws -> [VideoFrame] {
            var frames: [VideoFrame] = []
            while let frame = try await segment.next() {
                frames.append(frame)
            }
            return frames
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

        // MARK: Windows and frame rates

        @Test("A segment holds the frames of its nodes' windows, the current one included")
        func windowRequirements() throws {
            let nodes: [any RenderNode] = try [Self.invert(), Self.blend(FrameRate(48)), ProbeFilterNode(window: FrameWindow(before: 1, after: 2))]
            #expect(try Self.runtime().requirements(for: nodes).heldInputFrames == 2 + 4)
        }

        @Test("A blend from 24 to 60 fps mixes two frames by the output's position and passes the input's frames", arguments: [
            VideoPixelFormat.nv12, .p010, .yuv420p10,
        ])
        func blends(_ format: VideoPixelFormat) async throws {
            let source = try Self.source(format, count: 3)
            let segment = try Self.segment([Self.blend(FrameRate(60))], source)
            #expect(segment.spec.frameRate == FrameRate(60))
            let outputs = try await Self.drain(segment)
            #expect(outputs.map(\.pts) == (0..<8).map { MediaTime(value: $0, timescale: 60) })
            #expect(outputs.allSatisfy { $0.duration == FrameRate(60).frameDuration && $0.generation == 2 && $0.fields == .progressive })
            for (index, output) in outputs.enumerated() {
                // Outputs 0 and 5 are at an input frame; the last follows the end of the third.
                let time = Double(index) * 0.4
                let current = source.frames[min(Int(time + 0.01), 2)]
                let position = time - Double(Int(time + 0.01))
                guard index % 5 != 0, index < 5 else {
                    #expect(output.pixelBuffer === current.pixelBuffer, "Output \(index) without a copy")
                    continue
                }
                let next = source.frames[Int(time) + 1]
                for plane in 0..<format.planeLayout.planeCount {
                    let from = samples(of: current.pixelBuffer, plane: plane, format: format)
                    let to = samples(of: next.pixelBuffer, plane: plane, format: format)
                    let values = samples(of: output.pixelBuffer, plane: plane, format: format)
                    let isMixed = zip(values, zip(from, to)).allSatisfy { value, ends in
                        abs(Double(value) - (Double(ends.0) * (1 - position) + Double(ends.1) * position)) <= 1
                    }
                    #expect(isMixed, "Output \(index), plane \(plane)")
                }
            }
            #expect(segment.submitted == 4)
        }

        @Test("Nodes around an interpolator run on every output, the passed ones too")
        func nodesAroundAnInterpolator() async throws {
            let source = try Self.source(.nv12, count: 3)
            let plain = try await Self.drain(Self.segment([Self.blend(FrameRate(48))], source))
            source.reset()
            let probe = try ProbeFilterNode("after")
            let nodes: [any RenderNode] = try [Self.invert(), Self.blend(FrameRate(48)), probe]
            let inverted = try await Self.drain(Self.segment(nodes, source))
            #expect(inverted.map(\.pts) == plain.map(\.pts) && plain.count == 6)
            for (output, expected) in zip(inverted, plain) {
                for plane in 0..<2 {
                    let values = samples(of: output.pixelBuffer, plane: plane, format: .nv12)
                    let isEqual = zip(values, samples(of: expected.pixelBuffer, plane: plane, format: .nv12)).allSatisfy { abs($0 - $1) <= 1 }
                    #expect(isEqual, "At \(output.pts), plane \(plane)")
                }
            }
            #expect(probe.passes.withLock { $0.map(\.indices) } == (1...6).map { [$0] }, "Each output of the interpolator is a frame of its own")
        }

        @Test("A node with a window of ±2 frames at the same rate gets its neighbors, repeated at the edges")
        func temporalWindow() async throws {
            let source = try Self.source(.nv12, count: 4)
            let probe = try ProbeFilterNode(window: FrameWindow(before: 2, after: 2))
            let outputs = try await Self.drain(Self.segment([probe], source))
            #expect(outputs.map(\.pts) == source.frames.map(\.pts))
            #expect(outputs.allSatisfy { $0.fields == source.frames[0].fields })
            #expect(probe.passes.withLock { $0 } == [
                [1, 1, 1, 2, 3], [1, 1, 2, 3, 4], [1, 2, 3, 4, 4], [2, 3, 4, 4, 4],
            ].map { ProbeFilterNode.Pass(indices: $0, position: 0) })
            for (output, input) in zip(outputs, source.frames) {
                let expected = samples(of: input.pixelBuffer, plane: 0, format: .nv12).map { 255 - $0 }
                #expect(samples(of: output.pixelBuffer, plane: 0, format: .nv12) == expected)
            }
        }

        @Test("A reset starts every group over, and no index returns")
        func resetSkipsAnIndex() async throws {
            let source = try Self.source(.nv12, count: 4)
            let first = try ProbeFilterNode("first", window: FrameWindow(before: 1))
            let second = try ProbeFilterNode("second", window: FrameWindow(before: 1))
            let segment = try Self.segment([first, second], source)
            for _ in 0..<3 {
                _ = try await segment.next()
            }
            source.reset()
            segment.reset()
            #expect(try await segment.next()?.pts == .zero)
            for probe in [first, second] {
                #expect(probe.passes.withLock { $0.map(\.indices) } == [[1, 1], [1, 2], [2, 3], [5, 5]], "\(probe.descriptor.id)")
            }
        }

        @Test("Outputs before the landing are not drawn, only timed", arguments: [true, false])
        func landing(keepsPicture: Bool) async throws {
            let source = try Self.source(.nv12, count: 6)
            let probe = try ProbeFilterNode(window: FrameWindow(after: 1)) { spec in
                spec.frameRate = FrameRate(48)
                if !keepsPicture { spec.size = PixelSize(width: 32, height: 16) }
            }
            let segment = try Self.segment([Self.invert(), probe], source)
            // The start of input frame 4, which output 8 has.
            segment.reset(landing: MediaTime(value: 4, timescale: 24).nanoseconds)
            let outputs = try await Self.drain(segment)
            #expect(outputs.map(\.pts) == (0..<12).map { MediaTime(value: $0, timescale: 48) })
            #expect(probe.passes.withLock { $0.map(\.position) } == [0.5, 0, 0.5, 0, 0], "From the output that lasts until the landing")
            let width = CVPixelBufferGetWidth(outputs[0].pixelBuffer)
            #expect(width == segment.spec.size.width)
            #expect(segment.submitted == 5)
        }

        @Test("An interpolator that changes the picture's size draws every output")
        func passesOnlyTheSamePicture() async throws {
            let source = try Self.source(.nv12, count: 2)
            let probe = try ProbeFilterNode(window: FrameWindow(after: 1), passesInputFrames: true) { $0.size = PixelSize(width: 32, height: 16) }
            let outputs = try await Self.drain(Self.segment([probe], source))
            #expect(outputs.map { CVPixelBufferGetWidth($0.pixelBuffer) } == [32, 32])
            #expect(probe.passes.withLock { $0.count } == 2)
        }

        @Test("With a window too, next() waits while downstream holds maxHeldFrames outputs")
        func windowWaitsForAnOutput() async throws {
            let source = try MockRootSource(spec: Self.spec(.nv12), count: 8)
            let segment = try Self.segment([Self.blend(FrameRate(96))], source, maxHeldFrames: 2)
            // The first is the input frame, not one of the pool's.
            var held = try [#require(try await segment.next()), #require(try await segment.next()), #require(try await segment.next())]
            #expect(held[0].pixelBuffer === source.frames[0].pixelBuffer)
            let returned = Flag()
            let pending = Task {
                defer { returned.value.store(true, ordering: .relaxed) }
                return try await segment.next()?.pts
            }
            try await Task.sleep(for: .milliseconds(50))
            let returnedEarly = returned.value.load(ordering: .relaxed)
            #expect(!returnedEarly)
            held.removeLast()
            #expect(try await pending.value == MediaTime(value: 3, timescale: 96))
            withExtendedLifetime(held) {}
        }

        @Test("makeSegment throws for a rate or a window it cannot run")
        func refusesRatesAndWindows() throws {
            func refusal(_ window: FrameWindow, _ rate: FrameRate?, input: FrameRate? = FrameRate(24)) throws -> String? {
                var spec = Self.spec(.nv12)
                spec.frameRate = input
                let source = try MockRootSource(spec: spec, count: 1)
                do {
                    _ = try Self.runtime().makeSegment([ProbeFilterNode(window: window) { $0.frameRate = rate }], input: source, maxHeldFrames: 1)
                } catch MetalError.unsupportedSegment(let reason) {
                    return reason
                }
                return nil
            }
            let rate = FrameRate(24)
            #expect(try refusal(FrameWindow(after: 1), FrameRate(60)) == nil)
            #expect(try refusal(.single, FrameRate(60)) == "probe raises the frame rate but does not read the next frame")
            #expect(try refusal(FrameWindow(before: 4), FrameRate(60)) == "probe raises the frame rate but does not read the next frame")
            #expect(try refusal(FrameWindow(after: 1), FrameRate(24_000, 1001)) == "probe lowers the frame rate")
            #expect(try refusal(FrameWindow(after: 1), nil) == "probe changes the frame rate from or to an unknown one")
            #expect(try refusal(FrameWindow(after: 1), FrameRate(60), input: nil) == "probe changes the frame rate from or to an unknown one")
            #expect(try refusal(FrameWindow(before: 4, after: 4), nil, input: nil) == nil, "A window alone needs no rate")
            #expect(try refusal(FrameWindow(before: 5), rate) == "probe reads more than 4 frames before or after")
            #expect(try refusal(FrameWindow(before: -1), rate) == "probe reads more than 4 frames before or after")
        }

        @Test("Outputs held in turn, as a read-ahead at 120 fps, make their textures once")
        func texturesOfALongReadAhead() async throws {
            let source = try MockRootSource(spec: Self.spec(.nv12), count: 200)
            let segment = try Self.segment([Self.invert()], source, maxHeldFrames: 68)
            var held: [VideoFrame] = []
            while let frame = try await segment.next() {
                held.append(frame)
                if held.count > 63 { held.removeFirst() }
            }
            #expect(segment.outputs.texturesCreated <= 68 * 2)
        }
    }
}

/// Field grids of soft telecine.
extension Metal4Tests.FrameSegmentTests {
    @Test("A retimed output leaves the input's time grid")
    func timeGrid() throws {
        var spec = Self.spec(.nv12)
        spec.timeGrid = FrameRate(60)
        let source = try MockRootSource(spec: spec, count: 1)
        #expect(try Self.segment([Self.invert()], source).spec.timeGrid == FrameRate(60))
        #expect(try Self.segment([Self.blend(FrameRate(60)), Self.invert()], source).spec.timeGrid == nil)
    }

    @Test("Soft telecine: a retiming node's positions follow the film's even time, by the fields the frames repeat")
    func telecine() async throws {
        var spec = Self.spec(.nv12)
        spec.frameRate = FrameRate(24_000, 1001)
        spec.timeGrid = FrameRate(60_000, 1001)
        let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { _, _ in YCbCr(y: 16, cb: 128, cr: 128) }
        let field = FrameRate(60_000, 1001).frameDuration
        // Of 3, 2, 3, and 2 fields; every duration is the average, as a container may give it.
        let frames = zip([Int64(0), 3, 5, 8], [UInt8(1), 0, 1, 0]).map { start, repeated in
            VideoFrame(
                pixelBuffer: buffer, pts: field * start, duration: FrameRate(24_000, 1001).frameDuration, color: .bt709,
                geometry: .identity, generation: 1, fields: FrameFields(order: .progressive, repeatedFields: repeated)
            )
        }
        let probe = try ProbeFilterNode(window: FrameWindow(after: 1)) { $0.frameRate = FrameRate(60_000, 1001) }
        _ = try await Self.drain(Self.segment([probe], MockRootSource(spec: spec, frames: frames)))
        let positions = probe.passes.withLock { $0.prefix(8).map { ($0.position * 1000).rounded() / 1000 } }
        #expect(positions == [0, 0.4, 0.8, 0.2, 0.6, 0, 0.4, 0.8])
    }
}
