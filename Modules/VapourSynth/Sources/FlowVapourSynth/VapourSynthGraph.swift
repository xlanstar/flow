import CoreVideo
import CVapourSynth
import Dispatch
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import os
import Synchronization

/// One evaluation of a segment's scripts in a VSScript environment, whose `video_in` is the segment's input; serves one
/// generation. The scripts run in order in the same environment, each reading the previous one's output as `video_in`.
// @unchecked Sendable: the VapourSynth handles are immutable and thread-safe; mutable state is in `exchange`.
final class VapourSynthGraph: @unchecked Sendable {
    /// Frames the source filter reports, as the input's length is unknown; small enough that filters multiplying it
    /// (doubling the rate, then interpolating) stay within `Int32`.
    static let inputLength: Int32 = 1 << 24
    /// Outputs requested ahead of the one `next()` waits for, so VapourSynth's threads work on several frames.
    static let lookahead = 4
    /// VapourSynth's frame cache, which grows to a quarter of the memory otherwise; a soft limit.
    static let maxCacheBytes: Int64 = 1 << 30

    let library: VapourSynthLibrary
    let exchange: FrameExchange
    let spec: StreamSpec
    /// The output frame rate differs from the input's, so the output times follow it from the generation's start.
    let isRetimed: Bool
    private let input: StreamSpec
    private let inputFormat: VSVideoFormat
    private let outputLength: Int
    private let script: OpaquePointer
    private let core: OpaquePointer
    private let output: OpaquePointer
    private var api: UnsafePointer<VSAPI> { library.api }

    /// Control plane, may block: evaluates the scripts (milliseconds for simple ones, longer for heavy ones such as
    /// QTGMC). `input` must be a layout of `VapourSynthFormat.inputs`.
    init(library: VapourSynthLibrary, scripts: [VapourSynthScript], input: StreamSpec) throws(VapourSynthError) {
        self.library = library
        self.input = input
        let api = library.api
        exchange = FrameExchange(api: api)
        guard let core = api.pointee.createCore(0) else { throw .call("cannot create a VapourSynth core") }
        _ = api.pointee.addLogHandler(Self.log, nil, nil, core)
        _ = api.pointee.setMaxCacheSize(Self.maxCacheBytes, core)
        // Owns the core from here on, even when it fails.
        guard let script = library.scriptAPI.pointee.createScript(core) else { throw .call("cannot create a VSScript environment") }
        self.core = core
        self.script = script
        do throws(VapourSynthError) {
            guard let inputFormat = VapourSynthFormat.videoFormat(of: input.pixelFormat, api: api, core: core) else {
                throw VapourSynthError.unsupportedInput("\(input.pixelFormat)")
            }
            self.inputFormat = inputFormat
            var clip = try Self.makeSource(input, format: inputFormat, exchange: exchange, api: api, core: core)
            for source in scripts {
                clip = try Self.evaluate(source, input: clip, containerFPS: input.frameRate?.perSecond ?? 0, in: script, library: library)
            }
            var color = input.color
            clip = try Self.convertForDisplay(clip, color: &color, size: input.size, api: api, core: core)
            output = clip
            let info = try Self.videoInfo(of: clip, api: api)
            guard let layout = VapourSynthFormat.layout(of: info.format) else {
                api.pointee.freeNode(clip)
                throw VapourSynthError.call("the output was not converted")
            }
            guard info.fpsNum > 0, info.fpsDen > 0 else {
                api.pointee.freeNode(clip)
                throw VapourSynthError.variableFrameRate
            }
            guard let rate = FrameRate(reducing: info.fpsNum, info.fpsDen) else {
                api.pointee.freeNode(clip)
                throw VapourSynthError.unsupportedOutput("frame rate \(info.fpsNum)/\(info.fpsDen)")
            }
            isRetimed = rate != input.frameRate
            outputLength = Int(info.numFrames)
            spec = StreamSpec(
                size: PixelSize(width: Int(info.width), height: Int(info.height)), pixelFormat: layout, color: color,
                hdr: input.hdr, geometry: input.geometry, frameRate: isRetimed ? rate : input.frameRate
            )
        } catch {
            library.scriptAPI.pointee.freeScript(script)
            throw error
        }
        exchange.finishEvaluation(isRetimed: isRetimed)
    }

    // MARK: Frames

    /// The next output, waiting for `pool` to have room; `nil` at the end or once retired. One call at a time.
    func next(from input: any FrameSource, into pool: PixelBufferPool) async throws -> VideoFrame? {
        let entered = exchange.state.withLock { state in
            guard !state.retired else { return false }
            exchange.activity.enter()
            return true
        }
        guard entered else { return nil }
        defer { exchange.activity.leave() }
        while true {
            // Inputs covering the output first: they give its time, and the end of the input ends the outputs.
            try await cover(exchange.state.withLock { $0.position }, from: input)
            let (event, version, requests) = exchange.state.withLock { state in
                let event = event(state)
                return (event, state.version, event == nil ? request(&state) : 0..<0)
            }
            for n in requests {
                api.pointee.getFrameAsync(Int32(n), output, Self.frameDone, Unmanaged.passUnretained(exchange).toOpaque())
            }
            switch event {
            case nil:
                await exchange.wait(after: version)
                try Task.checkCancellation()
            case .retired, .ended:
                return nil
            case .failed(let error):
                throw error
            case .demand(let index):
                try await pull(through: index, from: input)
            case .output(let index, let frame):
                // The output stays in the exchange until copied, so a cancelled or failed call leaves it for the next.
                let buffer = try await Self.buffer(from: pool)
                try PlaneCopy.copy(frame.pointer, into: buffer, layout: spec.pixelFormat, size: spec.size, api: api)
                let timing = exchange.state.withLock { state in
                    state.outputs[index] = nil
                    state.position = index + 1
                    return timing(of: index, &state)
                }
                api.pointee.freeFrame(frame.pointer)
                return VideoFrame(
                    pixelBuffer: buffer, pts: timing.pts, duration: timing.duration, color: spec.color, geometry: timing.geometry,
                    generation: timing.generation
                )
            }
        }
    }

    private enum Event {
        case retired
        case ended
        case failed(VapourSynthError)
        case demand(Int)
        case output(Int, FrameExchange.Frame)
    }

    /// What `next()` does now; `nil` to wait.
    /// A free buffer, waiting while downstream holds the pool's allocation threshold. CoreVideo does not tell when a
    /// buffer returns, so it polls; downstream holds them all only when its queue is full, when the core stops pulling
    /// anyway.
    private static func buffer(from pool: PixelBufferPool) async throws -> CVPixelBuffer {
        while true {
            switch pool.makeBuffer() {
            case .buffer(let buffer): return buffer
            case .exhausted: try await Task.sleep(for: .milliseconds(1))
            case .failed(let status): throw VapourSynthError.call("CVPixelBufferPoolCreatePixelBuffer failed: \(status)")
            }
        }
    }

    private func event(_ state: FrameExchange.State) -> Event? {
        if state.retired { return .retired }
        let position = state.position
        if position >= outputCount(state) { return .ended }
        switch state.outputs[position] {
        case .failure(let error)?: return .failed(error)
        case .success(let frame)?: return .output(position, frame)
        case nil: break
        }
        if let demand = state.demand { return .demand(demand) }
        return nil
    }

    /// Outputs to request now, up to `lookahead` from the position; entered in `activity`.
    private func request(_ state: inout FrameExchange.State) -> Range<Int> {
        let upper = min(state.position + Self.lookahead, outputCount(state))
        guard upper > state.requested else { return 0..<0 }
        defer { state.requested = upper }
        for _ in state.requested..<upper {
            exchange.activity.enter()
        }
        return state.requested..<upper
    }

    /// Outputs in the generation: the script's length, and once the input ended, the outputs before its end.
    private func outputCount(_ state: FrameExchange.State) -> Int {
        guard let end = state.inputEnd else { return outputLength }
        guard isRetimed, let first = state.first, let last = state.last, let rate = spec.frameRate else { return min(outputLength, end) }
        // Outputs whose time is before the input's end: ceil((end - start) × rate).
        let span = last.pts + last.duration - first.pts
        let numerator = span.value * Int64(rate.numerator)
        let denominator = Int64(span.timescale) * Int64(rate.denominator)
        return min(outputLength, Int((numerator + denominator - 1) / denominator))
    }

    /// Output `index`'s time: input `index`'s without retiming, else from the first input's at the output rate.
    private func timing(of index: Int, _ state: inout FrameExchange.State) -> FrameExchange.Input {
        // swiftlint:disable:next force_unwrapping - `cover` pulled the first input before any output
        var timing = state.first!
        if isRetimed, let rate = spec.frameRate {
            timing.pts += rate.frameDuration * Int64(index)
            timing.duration = rate.frameDuration
        } else if let input = state.inputs.removeValue(forKey: index) {
            timing = input
        } else {
            // Past the input's end or before its window: continue from the first frame's duration.
            timing.pts += timing.duration * Int64(index)
        }
        return timing
    }

    /// Pulls inputs until they cover output `position`: input `position` without retiming, else an input ending after the
    /// output's time; or until the input ends.
    private func cover(_ position: Int, from input: any FrameSource) async throws {
        while let next = exchange.state.withLock({ state -> Int? in
            if state.retired || state.inputEnd != nil { return nil }
            guard isRetimed, let first = state.first, let last = state.last, let rate = spec.frameRate else {
                return state.received > position ? nil : state.received
            }
            return last.pts + last.duration > first.pts + rate.frameDuration * Int64(position) ? nil : state.received
        }) {
            try await pull(through: next, from: input)
        }
    }

    /// Pulls inputs into VapourSynth frames until input `index` arrived or the input ended, then wakes the source
    /// filter. A cancelled pull leaves the source filter waiting for the next `next()`.
    private func pull(through index: Int, from input: any FrameSource) async throws {
        do {
            while exchange.state.withLock({ !$0.retired && $0.received <= index && $0.inputEnd == nil }) {
                guard let frame = try await input.next() else {
                    exchange.endInput()
                    break
                }
                var format = inputFormat
                let size = self.input.size
                guard let vsFrame = api.pointee.newVideoFrame(&format, Int32(size.width), Int32(size.height), nil, core) else {
                    throw VapourSynthError.call("cannot allocate an input frame")
                }
                do {
                    try PlaneCopy.copy(frame.pixelBuffer, layout: self.input.pixelFormat, size: self.input.size, into: vsFrame, api: api)
                } catch {
                    api.pointee.freeFrame(vsFrame)
                    throw error
                }
                setProperties(of: vsFrame, from: frame)
                let timing = FrameExchange.Input(pts: frame.pts, duration: frame.duration, geometry: frame.geometry, generation: frame.generation)
                exchange.add(FrameExchange.Frame(pointer: vsFrame), timing, keepsTiming: !isRetimed)
            }
            exchange.wakeSource()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            exchange.failInput(error)
            throw error
        }
    }

    /// Frame properties scripts and `resize` read: color (H.273 code points, as VapourSynth uses) and duration.
    private func setProperties(of frame: OpaquePointer, from input: VideoFrame) {
        let properties = api.pointee.getFramePropertiesRW(frame)
        let color = input.color
        let values: [(String, Int64)] = [
            ("_Matrix", Int64(color.matrix.h273)),
            ("_Primaries", Int64(color.primaries.h273)),
            ("_Transfer", Int64(color.transfer.h273)),
            ("_ColorRange", color.range == .full ? 0 : 1),
            ("_DurationNum", input.duration.value),
            ("_DurationDen", Int64(input.duration.timescale)),
        ] + (color.chromaLocation.h273.map { [("_ChromaLocation", Int64($0))] } ?? [])
        for (key, value) in values {
            _ = api.pointee.mapSetInt(properties, key, value, Int32(maReplace.rawValue))
        }
    }

    // MARK: Teardown

    /// Ends the generation: fails waiting requests, then frees the graph off VapourSynth's threads once no request or
    /// `next()` is in progress. A request in progress cannot be stopped.
    func retire() {
        exchange.retire()
        exchange.activity.notify(queue: .global(qos: .utility)) { [self] in
            exchange.releaseFrames()
            api.pointee.freeNode(output)
            library.scriptAPI.pointee.freeScript(script)
        }
    }
}

extension FrameRate {
    /// `numerator / denominator` reduced to fit `Int32`; `nil` when it does not or is not positive.
    fileprivate init?(reducing numerator: Int64, _ denominator: Int64) {
        guard numerator > 0, denominator > 0 else { return nil }
        var (a, b) = (numerator, denominator)
        while b != 0 { (a, b) = (b, a % b) }
        let divisor = a
        guard let numerator = Int32(exactly: numerator / divisor), let denominator = Int32(exactly: denominator / divisor) else {
            return nil
        }
        self.init(numerator, denominator)
    }
}

// Building the graph.
extension VapourSynthGraph {
    /// The `video_in` clip: a source filter whose frames come from `exchange`.
    static func makeSource(
        _ input: StreamSpec, format: VSVideoFormat, exchange: FrameExchange, api: UnsafePointer<VSAPI>, core: OpaquePointer
    ) throws(VapourSynthError) -> OpaquePointer {
        var info = VSVideoInfo(
            format: format, fpsNum: Int64(input.frameRate?.numerator ?? 0), fpsDen: Int64(input.frameRate?.denominator ?? 0),
            width: Int32(input.size.width), height: Int32(input.size.height), numFrames: inputLength
        )
        let size = input.size
        guard size.width % (1 << format.subSamplingW) == 0, size.height % (1 << format.subSamplingH) == 0 else {
            throw .unsupportedInput("\(size.width)×\(size.height) is not a multiple of the chroma subsampling")
        }
        // The exchange outlives the core: the graph keeps it until the core is freed.
        let instance = Unmanaged.passUnretained(exchange).toOpaque()
        guard let node = api.pointee.createVideoFilter2(
            "FlowInput", &info, Self.sourceGetFrame, nil, Int32(fmUnordered.rawValue), nil, 0, instance, core
        ) else {
            throw .call("cannot create the input clip")
        }
        // The exchange's window caches the inputs already; VapourSynth's cache would hold a second reference to each.
        api.pointee.setCacheMode(node, Int32(cmForceDisable.rawValue))
        return node
    }

    /// Evaluates `script` with `input` as `video_in` and mpv's `container_fps` (0 if variable), which scripts written
    /// for mpv read; returns its output 0. Consumes `input`'s reference.
    static func evaluate(
        _ script: VapourSynthScript, input: OpaquePointer, containerFPS: Double, in environment: OpaquePointer,
        library: VapourSynthLibrary
    ) throws(VapourSynthError) -> OpaquePointer {
        let api = library.api
        let variables = api.pointee.createMap()
        defer { api.pointee.freeMap(variables) }
        _ = api.pointee.mapConsumeNode(variables, "video_in", input, Int32(maReplace.rawValue))
        _ = api.pointee.mapSetFloat(variables, "container_fps", containerFPS, Int32(maReplace.rawValue))
        for (name, argument) in script.arguments {
            switch argument {
            case .bool(let value): _ = api.pointee.mapSetInt(variables, name, value ? 1 : 0, Int32(maReplace.rawValue))
            case .integer(let value): _ = api.pointee.mapSetInt(variables, name, Int64(value), Int32(maReplace.rawValue))
            case .number(let value): _ = api.pointee.mapSetFloat(variables, name, value, Int32(maReplace.rawValue))
            case .string(let value):
                _ = api.pointee.mapSetData(variables, name, value, Int32(value.utf8.count), Int32(dtUtf8.rawValue), Int32(maReplace.rawValue))
            }
        }
        let scriptAPI = library.scriptAPI.pointee
        guard scriptAPI.setVariables(environment, variables) == 0 else { throw .call("cannot set the script's variables") }
        guard scriptAPI.evaluateBuffer(environment, script.source, script.name) == 0 else {
            let message = scriptAPI.getError(environment).map { String(cString: $0) } ?? "evaluation failed"
            throw .script(name: script.name, message: message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let node = scriptAPI.getOutputNode(environment, 0) else { throw .noOutput(name: script.name) }
        guard api.pointee.getNodeType(node) == Int32(mtVideo.rawValue) else {
            api.pointee.freeNode(node)
            throw .unsupportedOutput("\(script.name) outputs audio")
        }
        return node
    }

    /// `clip`, converted to a three-plane Y'CbCr layout with `resize.Bicubic` if it is not one. Consumes `clip`'s
    /// reference.
    static func convertForDisplay(
        _ clip: OpaquePointer, color: inout ColorInfo, size: PixelSize, api: UnsafePointer<VSAPI>, core: OpaquePointer
    ) throws(VapourSynthError) -> OpaquePointer {
        let info = try videoInfo(of: clip, api: api)
        let failure: String? = if info.format.colorFamily == Int32(cfUndefined.rawValue) {
            "the format varies"
        } else if info.width == 0 || info.height == 0 {
            "the size varies"
        } else {
            nil
        }
        if let failure {
            api.pointee.freeNode(clip)
            throw .unsupportedOutput(failure)
        }
        guard VapourSynthFormat.layout(of: info.format) == nil else { return clip }
        let target = VapourSynthFormat.conversion(of: info.format)
        let subsampling = target.chromaSubsampling ?? .yuv444
        let id = api.pointee.queryVideoFormatID(
            Int32(cfYUV.rawValue), Int32(stInteger.rawValue), Int32(target.bitDepth),
            Int32(subsampling.horizontalFactor.trailingZeroBitCount), Int32(subsampling.verticalFactor.trailingZeroBitCount), core
        )
        let arguments = api.pointee.createMap()
        defer { api.pointee.freeMap(arguments) }
        _ = api.pointee.mapConsumeNode(arguments, "clip", clip, Int32(maReplace.rawValue))
        _ = api.pointee.mapSetInt(arguments, "format", Int64(id), Int32(maReplace.rawValue))
        // The output is labeled with the input's color, so convert to its range, and from RGB to its matrix.
        let range = color.range == .full ? "full" : "limited"
        _ = api.pointee.mapSetData(arguments, "range_s", range, Int32(range.utf8.count), Int32(dtUtf8.rawValue), Int32(maReplace.rawValue))
        if info.format.colorFamily == Int32(cfRGB.rawValue) {
            let matrix = color.resolved(for: size).matrix
            color.matrix = matrix == .identity || matrix == .unspecified ? .bt709 : matrix
            _ = api.pointee.mapSetInt(arguments, "matrix", Int64(color.matrix.h273), Int32(maReplace.rawValue))
        }
        guard let resize = api.pointee.getPluginByID("com.vapoursynth.resize", core),
              let result = api.pointee.invoke(resize, "Bicubic", arguments) else {
            throw .call("no resize plugin to convert the output to \(target)")
        }
        defer { api.pointee.freeMap(result) }
        if let error = api.pointee.mapGetError(result) {
            throw .unsupportedOutput("cannot convert to \(target): \(String(cString: error))")
        }
        guard let converted = api.pointee.mapGetNode(result, "clip", 0, nil) else { throw .call("resize returned no clip") }
        return converted
    }

    /// VapourSynth's messages go to Flow's log.
    static let log: VSLogHandler = { type, message, _ in
        guard let message else { return }
        let level: OSLogType = switch Int(type) {
        case Int(mtDebug.rawValue): .debug
        case Int(mtInformation.rawValue): .info
        case Int(mtWarning.rawValue): .default
        default: .error
        }
        vapourSynthLog.publish(level, String(cString: message))
    }

    // VapourSynth passes the instance data and API given to createVideoFilter2.
    static let sourceGetFrame: VSFilterGetFrame = { n, _, instance, _, context, _, api in
        guard let instance, let api else { return nil }
        switch Unmanaged<FrameExchange>.fromOpaque(instance).takeUnretainedValue().input(Int(n)) {
        case .success(let frame):
            return frame
        case .failure(let failure):
            api.pointee.setFilterError(failure.message, context)
            return nil
        }
    }

    // VapourSynth passes the user data given to getFrameAsync.
    static let frameDone: VSFrameDoneCallback = { context, frame, n, _, error in
        guard let context else { return }
        Unmanaged<FrameExchange>.fromOpaque(context).takeUnretainedValue()
            .finish(Int(n), frame: frame, error: error.map { String(cString: $0) })
    }

    static func videoInfo(of node: OpaquePointer, api: UnsafePointer<VSAPI>) throws(VapourSynthError) -> VSVideoInfo {
        guard let info = api.pointee.getVideoInfo(node) else { throw .call("a clip without video info") }
        return info.pointee
    }
}
