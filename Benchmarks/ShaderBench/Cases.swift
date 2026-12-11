import CoreVideo
import FlowEffects
import FlowGraph
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import FlowPlayerAPI
import Foundation

/// A plan and what draws it.
struct BuiltCase {
    var plan: DisplayPlan
    var nodes: [any ShaderNode]
    var states: [(any NodeState)?]
    var frame: VideoFrame
    var overlay: OverlayFrame?
}

/// One measured configuration: a source, how it is drawn, and the nodes offered to the graph.
struct BenchCase {
    var id: String
    var source: PixelSize
    var format: VideoPixelFormat = .nv12
    var color: ColorInfo = .sdr709
    var hdr: HDRMetadata?
    var output: PixelSize = .hd
    var headroom: Double = 1
    var options = RenderOptions()
    var overlay = false
    /// Every frame after the first redraws `overlay` on the kept `OUTPUT` (`DisplayPlan.redrawPasses`).
    var redraw = false
    /// FlowEffects nodes offered, as `EffectsModule` registers them.
    var scaler: ScalerFilter?
    var sharpen: Int = 0

    func build() throws -> BuiltCase {
        let input = DisplayGraphInput(
            source: StreamSpec(
                size: source,
                pixelFormat: format,
                color: color,
                hdr: hdr,
                geometry: .identity
            ),
            options: options,
            outputSize: output,
            headroom: headroom,
            overlay: overlay
        )
        var offered: [any RenderNode] = []
        if let scaler { try offered.append(ScalerNode(scaler)) }
        if sharpen > 0 { try offered.append(SharpenNode()) }
        let nodes = offered.isEmpty ? nil : DisplayNodes(
            runtime: Metal4DisplayRuntime.runtimeID,
            nodes: offered,
            properties: [PropertyKey<Int>.renderSharpen.name: .int(sharpen)]
        )
        let compiled = try DisplayGraph.compile(input, nodes: nodes)
        if scaler != nil, !compiled.nodes.contains(where: { $0 is ScalerNode }) { throw BenchError("scaler not in plan") }
        if sharpen > 0, !compiled.nodes.contains(where: { $0 is SharpenNode }) { throw BenchError("sharpen not in plan") }
        let frame = try VideoFrame(
            pixelBuffer: Pattern.frame(format, size: source, range: color.range),
            pts: MediaTime(value: 0, timescale: 24),
            duration: MediaTime(value: 1, timescale: 24),
            color: color,
            geometry: .identity,
            generation: 1
        )
        let overlayFrame = try overlay ? OverlayFrame(
            image: Pattern.overlay(width: output.width * 2 / 3, height: output.height * 2 / 15),
            rect: PixelRect(x: output.width / 6, y: output.height * 5 / 6, width: output.width * 2 / 3, height: output.height * 2 / 15),
            target: OverlayTarget(size: compiled.plan.output.size, video: compiled.plan.geometry.destination)
        ) : nil
        return BuiltCase(plan: compiled.plan, nodes: compiled.nodes, states: compiled.states, frame: frame, overlay: overlayFrame)
    }

    static let all: [BenchCase] = {
        let uhd = PixelSize.uhd, hd = PixelSize.hd
        let p720 = PixelSize(width: 1280, height: 720)
        var cases = [
            // The built-in pass alone: Minimal plans.
            BenchCase(id: "display.nv12.1080p", source: hd),
            BenchCase(id: "display.nv12.1080p-up-2160p", source: hd, output: uhd),
            BenchCase(id: "display.nv12.2160p-down-1080p", source: uhd),
            BenchCase(id: "display.yuv420p.1080p", source: hd, format: .yuv420p),
            BenchCase(id: "display.p010-sdr.1080p", source: hd, format: .p010),
            // PERF-01: the compositor tone maps.
            BenchCase(id: "display.p010-pq.2160p-down-1080p", source: uhd, format: .p010, color: .pq, hdr: .hdr10, headroom: 16),
            BenchCase(id: "display.p010-pq.2160p", source: uhd, format: .p010, color: .pq, hdr: .hdr10, output: uhd, headroom: 16),
            // The graph's tone mapping (render.tonemap=bt2390) to an EDR display, and to SDR.
            BenchCase(
                id: "display.p010-pq-bt2390.2160p", source: uhd, format: .p010, color: .pq, hdr: .hdr10, output: uhd, headroom: 4,
                options: RenderOptions(toneMapper: .bt2390)
            ),
            BenchCase(
                id: "display.p010-pq-bt2390-sdr.2160p", source: uhd, format: .p010, color: .pq, hdr: .hdr10, output: uhd,
                options: RenderOptions(toneMapper: .bt2390)
            ),
            BenchCase(
                id: "display.p010-hlg-bt2390.2160p", source: uhd, format: .p010, color: .hlg, output: uhd, headroom: 4,
                options: RenderOptions(toneMapper: .bt2390)
            ),
            BenchCase(
                id: "display.adjust.1080p", source: hd,
                options: RenderOptions(adjustment: UserColorAdjustment(brightness: 10, contrast: 10, saturation: 20, gamma: 10))
            ),
            BenchCase(
                id: "display.adjust-pq.2160p", source: uhd, format: .p010, color: .pq, hdr: .hdr10, output: uhd, headroom: 16,
                options: RenderOptions(adjustment: UserColorAdjustment(brightness: 10, contrast: 10, saturation: 20, gamma: 10))
            ),
            BenchCase(id: "display.overlay.1080p", source: hd, overlay: true),
            BenchCase(id: "display.overlay-pq.2160p", source: uhd, format: .p010, color: .pq, hdr: .hdr10, output: uhd, headroom: 16, overlay: true),
            // A display node pass at the scaled hook, 1:1.
            BenchCase(id: "sharpen.1080p", source: hd, sharpen: 50),
            BenchCase(id: "sharpen.2160p", source: uhd, output: uhd, sharpen: 50),
        ]
        // FlowEffects scalers: up in sigmoid light, down in linear light (render.scale-light=auto).
        for filter in ScalerFilter.allCases {
            cases.append(BenchCase(id: "scale.\(filter.rawValue).1080p-up-2160p", source: hd, output: uhd, scaler: filter))
        }
        for filter in [ScalerFilter.lanczos, .ewaLanczos, .mitchell] {
            cases.append(BenchCase(id: "scale.\(filter.rawValue).2160p-down-1080p", source: uhd, scaler: filter))
        }
        cases += [
            BenchCase(id: "scale.lanczos.720p-up-2160p", source: p720, output: uhd, scaler: .lanczos),
            BenchCase(id: "scale.lanczos.pq.2160p-down-1080p", source: uhd, format: .p010, color: .pq, hdr: .hdr10, headroom: 16, scaler: .lanczos),
            BenchCase(id: "scale.lanczos+sharpen.1080p-up-2160p", source: hd, output: uhd, scaler: .lanczos, sharpen: 50),
        ]
        // Multi-pass plans with subtitles: each frame in full, and only the redraw of a new overlay on the same frame.
        let overlaid = [
            BenchCase(id: "sharpen+overlay.2160p", source: uhd, output: uhd, overlay: true, sharpen: 50),
            BenchCase(id: "scale.lanczos+sharpen+overlay.1080p-up-2160p", source: hd, output: uhd, overlay: true, scaler: .lanczos, sharpen: 50),
        ]
        for item in overlaid {
            var redraw = item
            redraw.id = "redraw.\(item.id)"
            redraw.redraw = true
            cases += [item, redraw]
        }
        return cases
    }()
}

extension PixelSize {
    static let hd = PixelSize(width: 1920, height: 1080)
    static let uhd = PixelSize(width: 3840, height: 2160)
}

extension ColorInfo {
    static let sdr709 = ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited, chromaLocation: .left)
    static let pq = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft)
    static let hlg = ColorInfo(primaries: .bt2020, transfer: .aribStdB67, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft)
}

extension HDRMetadata {
    static let hdr10 = HDRMetadata(displayLuminance: 0.0001...1000, maxCLL: 1000, maxFALL: 400)
}

/// Synthetic pictures: smooth gradients with fine detail and noise, so neither caches nor compression see flat planes.
enum Pattern {
    static func frame(_ format: VideoPixelFormat, size: PixelSize, range: ColorRange) throws -> CVPixelBuffer {
        let buffer = try make(width: size.width, height: size.height, cvFormat: format.cvPixelFormat(range: range))
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let planar = CVPixelBufferIsPlanar(buffer)
        let planes = planar ? CVPixelBufferGetPlaneCount(buffer) : 1
        let maxCode = Double((1 << format.bitDepth) - 1)
        let shift = format.bytesPerSample == 2 && format.alignment == .high ? 16 - format.bitDepth : 0
        for plane in 0..<planes {
            let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer)
            let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
            let rowBytes = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) : CVPixelBufferGetBytesPerRow(buffer)
            guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, plane) : CVPixelBufferGetBaseAddress(buffer)
            else { throw BenchError("no plane \(plane)") }
            let components = format.planeLayout.components(ofPlane: plane)
            let chroma = plane > 0
            let sx = Double(size.width) / Double(width), sy = Double(size.height) / Double(height)
            for y in 0..<height {
                let row = base.advanced(by: y * rowBytes)
                for x in 0..<width {
                    for component in 0..<components {
                        let value = sample(Double(x) * sx, Double(y) * sy, channel: chroma ? plane + component : 0, chroma: chroma)
                        let code = (value * maxCode).rounded()
                        if format.bytesPerSample == 1 {
                            row.storeBytes(of: UInt8(code), toByteOffset: x * components + component, as: UInt8.self)
                        } else {
                            row.storeBytes(of: UInt16(code) << shift, toByteOffset: (x * components + component) * 2, as: UInt16.self)
                        }
                    }
                }
            }
        }
        return buffer
    }

    /// Premultiplied BGRA: subtitle-like bars with soft edges over transparency.
    static func overlay(width: Int, height: Int) throws -> CVPixelBuffer {
        let buffer = try make(width: width, height: height, cvFormat: kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw BenchError("no overlay") }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes)
            for x in 0..<width {
                let glyph = (sin(Double(x) * 0.21) * cos(Double(y) * 0.17) + 1) / 2
                let alpha = glyph > 0.6 ? 1.0 : glyph > 0.4 ? (glyph - 0.4) * 5 : 0
                let a = UInt8(alpha * 255)
                let shade = UInt8(alpha * (0.6 + 0.4 * Double(x % 7) / 7) * 255)
                row.storeBytes(of: SIMD4<UInt8>(shade, shade, UInt8(alpha * 230), a), toByteOffset: x * 4, as: SIMD4<UInt8>.self)
            }
        }
        return buffer
    }

    /// In [0.07, 0.93]: within limited range's codes too.
    private static func sample(_ x: Double, _ y: Double, channel: Int, chroma: Bool) -> Double {
        let phase = Double(channel) * 1.7
        let smooth = chroma
            ? 0.5 + 0.3 * sin(x * 0.004 + phase) * cos(y * 0.005 - phase)
            : 0.15 + 0.7 * (x / 3840 * 0.6 + y / 2160 * 0.4)
        let detail = 0.08 * sin(x * 0.9 + y * 0.31 + phase) * sin(y * 0.7)
        var hash = UInt64(x) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(y) &* 0xC2B2_AE3D_27D4_EB4F ^ UInt64(channel)
        hash ^= hash >> 29
        let noise = (Double(hash & 0xFFFF) / 65_535 - 0.5) * 0.04
        return min(max(smooth + detail + noise, 0.07), 0.93)
    }

    private static func make(width: Int, height: Int, cvFormat: OSType) throws -> CVPixelBuffer {
        let attributes = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, cvFormat, attributes, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw BenchError("CVPixelBufferCreate \(status)") }
        return buffer
    }
}
