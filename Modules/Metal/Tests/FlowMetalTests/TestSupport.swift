@_spi(Benchmark) @testable import FlowMetal
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Foundation
import IOSurface
import Metal
import Synchronization
import Testing

// Test-only helpers. CPU pixel access (`CVPixelBufferLockBaseAddress`, `IOSurfaceLock`) is allowed here and nowhere
// else in the module (docs/benchmark.md#zero-copy).

/// One context for all tests: compiling pipelines once keeps the suite fast.
let sharedContext: Metal4Context? = try? Metal4Context()

/// Y'CbCr code values of one pixel.
struct YCbCr: Equatable, CustomStringConvertible {
    var y: Int
    var cb: Int
    var cr: Int

    var description: String { "(\(y), \(cb), \(cr))" }
}

/// 8-bit or 10-bit RGB read back from a target.
struct RGB: Equatable, CustomStringConvertible {
    var red: Int
    var green: Int
    var blue: Int

    var description: String { "(\(red), \(green), \(blue))" }

    func isClose(to other: RGB, tolerance: Int) -> Bool {
        abs(red - other.red) <= tolerance && abs(green - other.green) <= tolerance && abs(blue - other.blue) <= tolerance
    }
}

/// Kr, Kb of the matrices the runtime specializes.
func lumaWeights(_ matrix: MatrixCoefficients) -> (kr: Double, kb: Double) {
    switch matrix {
    case .bt2020NCL: (0.2627, 0.0593)
    case .smpte170m, .bt470bg: (0.299, 0.114)
    default: (0.2126, 0.0722)
    }
}

/// R'G'B' in [0, 1] → integer Y'CbCr codes (ITU-T H.273 quantization).
func quantizedYCbCr(_ rgb: SIMD3<Double>, matrix: MatrixCoefficients, range: ColorRange, bitDepth: Int) -> YCbCr {
    let (kr, kb) = lumaWeights(matrix)
    let y = kr * rgb.x + (1 - kr - kb) * rgb.y + kb * rgb.z
    let cb = (rgb.z - y) / (2 - 2 * kb)
    let cr = (rgb.x - y) / (2 - 2 * kr)
    let steps = Double(1 << (bitDepth - 8))
    let maxCode = Double((1 << bitDepth) - 1)
    let half = Double(1 << (bitDepth - 1))
    // Full-range chroma of saturated colors rounds past the top code; clamp like an encoder would.
    func code(_ value: Double) -> Int { Int(min(max(value.rounded(), 0), maxCode)) }
    if range == .full {
        return YCbCr(y: code(y * maxCode), cb: code(cb * maxCode + half), cr: code(cr * maxCode + half))
    }
    return YCbCr(y: code(steps * (219 * y + 16)), cb: code(steps * (224 * cb + 128)), cr: code(steps * (224 * cr + 128)))
}

/// Code values (fractional for interpolated chroma) → expected output in `outputBits`, computed in double precision.
func expectedRGB(_ code: YCbCr, matrix: MatrixCoefficients, range: ColorRange, bitDepth: Int, outputBits: Int) -> RGB {
    expectedRGB(y: Double(code.y), cb: Double(code.cb), cr: Double(code.cr), matrix: matrix, range: range, bitDepth: bitDepth, outputBits: outputBits)
}

// swiftlint:disable:next function_parameter_count - Mirrors the conversion inputs one to one.
func expectedRGB(y codeY: Double, cb codeCb: Double, cr codeCr: Double, matrix: MatrixCoefficients, range: ColorRange, bitDepth: Int, outputBits: Int) -> RGB {
    let (kr, kb) = lumaWeights(matrix)
    let kg = 1 - kr - kb
    let steps = Double(1 << (bitDepth - 8))
    let maxCode = Double((1 << bitDepth) - 1)
    let half = Double(1 << (bitDepth - 1))
    let y, cb, cr: Double
    if range == .full {
        (y, cb, cr) = (codeY / maxCode, (codeCb - half) / maxCode, (codeCr - half) / maxCode)
    } else {
        y = (codeY - 16 * steps) / (219 * steps)
        cb = (codeCb - 128 * steps) / (224 * steps)
        cr = (codeCr - 128 * steps) / (224 * steps)
    }
    let red = y + (2 - 2 * kr) * cr
    let green = y - (2 * kb * (1 - kb) / kg) * cb - (2 * kr * (1 - kr) / kg) * cr
    let blue = y + (2 - 2 * kb) * cb
    let scale = Double((1 << outputBits) - 1)
    func quantize(_ value: Double) -> Int { Int((min(max(value, 0), 1) * scale).rounded()) }
    return RGB(red: quantize(red), green: quantize(green), blue: quantize(blue))
}

/// IOSurface-backed buffer in `format`; `pixel` gives the code values at each luma position (chroma from the top-left
/// luma of each chroma texel, so keep those blocks uniform).
func makePixelBuffer(
    _ format: VideoPixelFormat,
    range: ColorRange,
    size: PixelSize,
    sourceLocation: SourceLocation = #_sourceLocation,
    pixel: (Int, Int) -> YCbCr
) throws -> CVPixelBuffer {
    let attributes: [CFString: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        kCVPixelBufferMetalCompatibilityKey: true,
    ]
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
        nil,
        size.width,
        size.height,
        format.cvPixelFormat(range: range),
        attributes as CFDictionary,
        &buffer
    )
    guard status == kCVReturnSuccess, let buffer else { throw TestError.pixelBuffer(status) }
    fill(buffer, format: format, sourceLocation: sourceLocation, pixel: pixel)
    return buffer
}

/// Writes code values into an existing buffer (e.g. from a pool); luma-only formats take only `y`. Codes outside
/// `format.bitDepth` record one issue and are not written: a trapping integer conversion would crash the test process
/// instead of failing the test.
func fill(
    _ buffer: CVPixelBuffer,
    format: VideoPixelFormat,
    sourceLocation: SourceLocation = #_sourceLocation,
    pixel: (Int, Int) -> YCbCr
) {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    // Luma-only buffers are not planar.
    let planar = CVPixelBufferIsPlanar(buffer)
    // swiftlint:disable:next force_unwrapping - A locked buffer always has a base address.
    let luma = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0)! : CVPixelBufferGetBaseAddress(buffer)!
    let lumaStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
    let bytes = format.bytesPerSample
    let codes = 0...(1 << format.bitDepth) - 1
    var outOfRange: Int?
    defer {
        if let outOfRange {
            Issue.record("Code \(outOfRange) exceeds \(format.bitDepth)-bit \(format)", sourceLocation: sourceLocation)
        }
    }
    func store(_ code: Int, in plane: UnsafeMutableRawPointer, at offset: Int) {
        guard codes.contains(code) else {
            outOfRange = outOfRange ?? code
            return
        }
        if bytes == 1 {
            plane.storeBytes(of: UInt8(code), toByteOffset: offset, as: UInt8.self)
        } else {
            // 10 bits in the high or low bits of each 16-bit sample.
            let shift = format.alignment == .high ? 16 - format.bitDepth : 0
            plane.storeBytes(of: UInt16(code << shift), toByteOffset: offset, as: UInt16.self)
        }
    }
    for y in 0..<CVPixelBufferGetHeight(buffer) {
        for x in 0..<CVPixelBufferGetWidth(buffer) {
            store(pixel(x, y).y, in: luma, at: y * lumaStride + x * bytes)
        }
    }
    // RGB: G, B, R in the planes of y, cb, cr, none subsampled.
    let subsampling = format.colorModel == .rgb ? .yuv444 : format.chromaSubsampling
    guard let subsampling, let cb = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return }
    // Interleaved CbCr in plane 1, or Cr in plane 2.
    let separate = format.planeLayout.planeCount > 2
    let cr = separate ? CVPixelBufferGetBaseAddressOfPlane(buffer, 2) : cb
    let (cbStride, crStride) = (CVPixelBufferGetBytesPerRowOfPlane(buffer, 1), CVPixelBufferGetBytesPerRowOfPlane(buffer, separate ? 2 : 1))
    let (sx, sy) = (subsampling.horizontalFactor, subsampling.verticalFactor)
    for cy in 0..<CVPixelBufferGetHeightOfPlane(buffer, 1) {
        for cx in 0..<CVPixelBufferGetWidthOfPlane(buffer, 1) {
            let code = pixel(cx * sx, cy * sy)
            let step = separate ? bytes : 2 * bytes
            store(code.cb, in: cb, at: cy * cbStride + cx * step)
            // swiftlint:disable:next force_unwrapping - A locked planar buffer has every plane's address.
            store(code.cr, in: cr!, at: cy * crStride + cx * step + (separate ? 0 : bytes))
        }
    }
}

/// Reads one pixel of an offscreen presenter's latest frame (bgra8Unorm or 10-bit); black before any.
func readPixel(_ presenter: OffscreenPresenter, x: Int, y: Int) -> RGB {
    guard let surface = presenter.lastTarget?.iosurface else {
        Issue.record("No frame rendered")
        return RGB(red: 0, green: 0, blue: 0)
    }
    return readPixel(surface, format: presenter.drawableFormat, x: x, y: y)
}

/// Reads one pixel of a `bgra8Unorm` or 10-bit target, as `readPixel(_:x:y:)`.
func readPixel(_ surface: IOSurfaceRef, format: DisplayPixelFormat, x: Int, y: Int) -> RGB {
    IOSurfaceLock(surface, .readOnly, nil)
    defer { IOSurfaceUnlock(surface, .readOnly, nil) }
    let row = IOSurfaceGetBaseAddress(surface).advanced(by: y * IOSurfaceGetBytesPerRow(surface))
    let word = row.load(fromByteOffset: x * 4, as: UInt32.self)
    switch format {
    case .rgb10a2Unorm:
        return RGB(red: Int(word & 0x3FF), green: Int((word >> 10) & 0x3FF), blue: Int((word >> 20) & 0x3FF))
    case .bgr10a2Unorm:
        return RGB(red: Int((word >> 20) & 0x3FF), green: Int((word >> 10) & 0x3FF), blue: Int(word & 0x3FF))
    default:
        return RGB(red: Int((word >> 16) & 0xFF), green: Int((word >> 8) & 0xFF), blue: Int(word & 0xFF))
    }
}

/// Reads one pixel of an offscreen presenter's latest `rgba16Float` frame as RGB.
func readLinearPixel(_ presenter: OffscreenPresenter, x: Int, y: Int) -> SIMD3<Float> {
    guard let surface = presenter.lastTarget?.iosurface, presenter.drawableFormat == .rgba16Float else {
        Issue.record("No rgba16Float frame rendered")
        return .zero
    }
    IOSurfaceLock(surface, .readOnly, nil)
    defer { IOSurfaceUnlock(surface, .readOnly, nil) }
    let row = IOSurfaceGetBaseAddress(surface).advanced(by: y * IOSurfaceGetBytesPerRow(surface))
    let pixel = row.load(fromByteOffset: x * 8, as: SIMD4<Float16>.self)
    return SIMD3(Float(pixel.x), Float(pixel.y), Float(pixel.z))
}

/// Minimal one-pass plan, as `FlowGraph` compiles it; `destination` defaults to the centered letterbox.
func makePlan(
    source: PixelSize,
    format: VideoPixelFormat,
    color: ColorInfo,
    rotation: Rotation = .none,
    mirrored: Bool = false,
    output: PixelSize,
    outputFormat: DisplayPixelFormat = .bgra8Unorm,
    outputColor: OutputColor? = nil
) -> DisplayPlan {
    let display = rotation.isQuarterTurn ? PixelSize(width: source.height, height: source.width) : source
    let destination = letterbox(display, in: output)
    // DisplayGraph omits the upsampling for 4:4:4 and luma only.
    let subsampling = format.chromaSubsampling.flatMap { $0 == .yuv444 ? nil : $0 }
    let pass = FusedPass(
        fetch: .source(.init(
            chromaUpsample: subsampling.map { .init(subsampling: $0, location: color.chromaLocation) },
            yuvToRGB: .init(matrix: .init(resolved: color.matrix), range: color.range, bitDepth: format.bitDepth)
        )),
        scale: true,
        output: .target
    )
    return DisplayPlan(
        source: .init(size: source, pixelFormat: format, color: color),
        output: .init(
            size: output,
            pixelFormat: outputFormat,
            color: outputColor ?? OutputColor(primaries: color.primaries, transfer: color.transfer, dynamicRange: .standard, toneMapping: .none)
        ),
        geometry: .init(rotation: rotation, mirrored: mirrored, displaySize: display, destination: destination),
        passes: [.fused(pass)]
    )
}

extension DisplayStep.YUVMatrix {
    /// `matrix`, which the test resolved as `FlowGraph` does.
    init(resolved matrix: MatrixCoefficients) {
        guard let value = Self(rawValue: matrix.rawValue) else { preconditionFailure("\(matrix) is not a step's matrix") }
        self = value
    }
}

extension DisplayPlan {
    /// Changes its fused pass `index` with `edit`.
    mutating func edit(pass index: Int = 0, _ edit: (inout FusedPass) -> Void) {
        guard case .fused(var pass) = passes[index] else { preconditionFailure("Pass \(index) is not fused") }
        edit(&pass)
        passes[index] = .fused(pass)
    }

    /// Its fused pass `index`.
    func fused(_ index: Int = 0) -> FusedPass {
        guard case .fused(let pass) = passes[index] else { preconditionFailure("Pass \(index) is not fused") }
        return pass
    }
}

/// Largest centered rectangle with the aspect of `content`.
func letterbox(_ content: PixelSize, in output: PixelSize) -> PixelRect {
    if output.width * content.height <= output.height * content.width {
        let height = output.width * content.height / content.width
        return PixelRect(x: 0, y: (output.height - height) / 2, width: output.width, height: height)
    }
    let width = output.height * content.width / content.height
    return PixelRect(x: (output.width - width) / 2, y: 0, width: width, height: output.height)
}

func makeFrame(
    _ buffer: CVPixelBuffer, color: ColorInfo, pts: Int64 = 0, generation: UInt32 = 1, fields: FrameFields = .progressive
) -> VideoFrame {
    VideoFrame(
        pixelBuffer: buffer,
        pts: MediaTime(value: pts, timescale: 24),
        duration: MediaTime(value: 1, timescale: 24),
        color: color,
        geometry: .identity,
        generation: generation,
        fields: fields
    )
}

/// Runtime, offscreen presenter, connection, and pipeline for `plan`.
struct Harness {
    let runtime: Metal4DisplayRuntime
    let presenter: OffscreenPresenter
    let connection: Metal4DisplayConnection
    let pipeline: Metal4DisplayPipeline

    var submitter: FrameSubmitter { connection.submitter }

    /// `drawable`: the presenter's size, `plan.output.size` by default; another is a drawable of another plan.
    init(_ plan: DisplayPlan, nodes: [any ShaderNode] = [], states: [(any NodeState)?] = [], drawable: PixelSize? = nil) throws {
        let context = try requireContext()
        runtime = Metal4DisplayRuntime(context: context)
        presenter = OffscreenPresenter(size: drawable ?? plan.output.size, pixelFormat: plan.output.pixelFormat)
        connection = try connect(runtime, presenter)
        let made = try connection.makePipeline(plan, nodes: nodes, states: states)
        guard let pipeline = made as? Metal4DisplayPipeline else { throw TestError.wrongPipeline }
        self.pipeline = pipeline
    }

    /// Renders `frame` on a display at `headroom` and waits for the GPU.
    func renderAndWait(_ frame: VideoFrame, headroom: Double = 1) {
        pipeline.render(frame, overlay: nil, for: vsync(headroom: headroom))
        submitter.waitUntilIdle()
    }
}

/// A vsync at time 0 on a display at `headroom`.
func vsync(headroom: Double = 1) -> VSyncTiming {
    VSyncTiming(targetTime: HostTime(nanoseconds: 0), presentationTime: HostTime(nanoseconds: 0), interval: 16_666_667, headroom: headroom)
}

/// `runtime.connect(presenter)` as the concrete connection.
func connect(_ runtime: Metal4DisplayRuntime, _ presenter: any Presenter) throws -> Metal4DisplayConnection {
    guard let connection = try runtime.connect(presenter) as? Metal4DisplayConnection else { throw TestError.wrongConnection }
    return connection
}

func requireContext() throws -> Metal4Context {
    guard let sharedContext else { throw TestError.noMetal4 }
    return sharedContext
}

enum TestError: Error {
    case noMetal4
    case pixelBuffer(CVReturn)
    case wrongPipeline
    case wrongConnection
}

/// A `Metal4FilterNode` that copies its current frame's inverse and keeps what each `encode` got.
final class ProbeFilterNode: Metal4FilterNode, Sendable {
    struct Pass: Equatable {
        /// Of the frames in the window, in time order.
        var indices: [UInt64]
        var position: Double
    }

    let descriptor: NodeDescriptor
    let pixelFormats: [VideoPixelFormat] = [.nv12, .p010]
    let window: FrameWindow
    let passesInputFrames: Bool
    let passes = Mutex<[Pass]>([])
    private let change: @Sendable (inout StreamSpec) -> Void
    private let kernel: InvertKernel

    /// `change`: turns the input's spec into the output's.
    init(
        _ id: String = "probe", window: FrameWindow = .single, passesInputFrames: Bool = false,
        change: @escaping @Sendable (inout StreamSpec) -> Void = { _ in }
    ) throws {
        descriptor = NodeDescriptor(id: id, placement: .frame)
        self.window = window
        self.passesInputFrames = passesInputFrames
        self.change = change
        kernel = try InvertKernel(context: requireContext())
    }

    func setQuality(_ level: Int) {}

    func prepare(input: StreamSpec, device: any MTLDevice) -> StreamSpec {
        var output = input
        change(&output)
        return output
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) {
        let indices = (-window.before...window.after).map { pass.frame($0).index }
        passes.withLock { $0.append(Pass(indices: indices, position: pass.position)) }
        for plane in 0..<pass.output.count {
            kernel.dispatch(encoder, input: pass.input[plane], output: pass.output[plane])
        }
    }
}
