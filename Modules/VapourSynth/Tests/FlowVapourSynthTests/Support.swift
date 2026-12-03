@testable import FlowVapourSynth
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Testing

/// The Homebrew install, loaded once per process; a failure skips the tests that run scripts. Like VSScript itself, it
/// runs `vapoursynth config` when `~/.config/vapoursynth/vapoursynth.toml` lacks the install.
let installedVapourSynth = Result { () throws(VapourSynthUnavailable) in try VapourSynthLibrary.load(VapourSynthLocator().locate()) }

/// Why the tests that run scripts are skipped.
var vapourSynthSkipReason: Comment {
    if case .failure(let reason) = installedVapourSynth { return Comment(rawValue: reason.description) }
    return ""
}

/// A node running `source`.
func scriptNode(
    _ source: String, name: String = "test.vpy", arguments: [String: VapourSynthScript.Argument] = [:]
) -> VapourSynthFilterNode {
    VapourSynthFilterNode(script: VapourSynthScript(source: source, name: name, arguments: arguments))
}

/// Sample `(x, y)` of plane `plane` (0 Y', 1 Cb, 2 Cr) in input frame `frame`, below `1 << bitDepth`.
func sample(_ x: Int, _ y: Int, plane: Int, frame: Int, bitDepth: Int) -> Int {
    (x * 7 + y * 13 + plane * 61 + frame * 5) % (1 << bitDepth)
}

/// Input frame `index` of `layout` filled with `sample`: high-bit layouts shift it up, bi-planar ones interleave CbCr.
func makeInput(_ layout: VideoPixelFormat, size: PixelSize, index: Int) throws -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(
        nil, size.width, size.height, layout.cvPixelFormat(range: .limited),
        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made
    )
    let buffer = try #require(made)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let shift = layout.alignment == .high ? layout.bytesPerSample * 8 - layout.bitDepth : 0
    for plane in 0..<layout.planeLayout.planeCount {
        let planeSize = layout.planeSize(plane, for: size)
        let components = layout.planeLayout.components(ofPlane: plane)
        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        for y in 0..<planeSize.height {
            for x in 0..<planeSize.width {
                for component in 0..<components {
                    let value = sample(x, y, plane: plane + component, frame: index, bitDepth: layout.bitDepth) << shift
                    let offset = y * stride + (x * components + component) * layout.bytesPerSample
                    if layout.bytesPerSample == 1 {
                        base.storeBytes(of: UInt8(value), toByteOffset: offset, as: UInt8.self)
                    } else {
                        base.storeBytes(of: UInt16(value), toByteOffset: offset, as: UInt16.self)
                    }
                }
            }
        }
    }
    return buffer
}

/// A root source of `count` frames of `layout`, filled by `makeInput`.
func makeSource(_ layout: VideoPixelFormat, size: PixelSize = PixelSize(width: 64, height: 36), count: Int,
                frameRate: FrameRate? = FrameRate(30)) throws -> MockRootSource {
    let spec = StreamSpec(size: size, pixelFormat: layout, color: .bt709, geometry: .identity, frameRate: frameRate)
    let duration = (frameRate ?? FrameRate(30)).frameDuration
    let frames = try (0..<count).map { index in
        try VideoFrame(
            pixelBuffer: makeInput(layout, size: size, index: index), pts: duration * Int64(index), duration: duration,
            color: .bt709, geometry: .identity, generation: 0
        )
    }
    return MockRootSource(spec: spec, frames: frames)
}

/// Samples of a three-plane buffer's plane, row by row.
func samples(of buffer: CVPixelBuffer, plane: Int) throws -> [[Int]] {
    let layout = try #require(VideoPixelFormat(cvPixelFormat: CVPixelBufferGetPixelFormatType(buffer)))
    let size = layout.planeSize(plane, for: PixelSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)))
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
    return (0..<size.height).map { y in
        (0..<size.width).map { x in
            let offset = y * stride + x * layout.bytesPerSample
            return layout.bytesPerSample == 1
                ? Int(base.load(fromByteOffset: offset, as: UInt8.self))
                : Int(base.load(fromByteOffset: offset, as: UInt16.self))
        }
    }
}

/// Every frame up to the end of the generation, all held: `maxHeldFrames` must cover them.
func drain(_ source: any FrameSource) async throws -> [VideoFrame] {
    var frames: [VideoFrame] = []
    while let frame = try await source.next() {
        frames.append(frame)
    }
    return frames
}
