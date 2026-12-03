@_spi(Benchmark) import FlowComposition
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import IOSurface
import simd
import Synchronization

/// One frame through the shipped player (`FlowModules.all`) on an offscreen display: load paused, exact seek to the
/// frame, read the drawable back.
@MainActor
enum Capture {
    /// The drawable's code values (`bgra8Unorm` or 10-bit), one word per pixel.
    struct Drawable {
        var size: PixelSize
        var format: DisplayPixelFormat
        var words: [UInt32]

        /// R'G'B' in [0, 1] at (`x`, `y`).
        func signal(x: Int, y: Int) -> SIMD3<Double> {
            let word = words[y * size.width + x]
            switch format {
            case .rgb10a2Unorm:
                return SIMD3(Double(word & 0x3FF), Double(word >> 10 & 0x3FF), Double(word >> 20 & 0x3FF)) / 1023
            case .bgr10a2Unorm:
                return SIMD3(Double(word >> 20 & 0x3FF), Double(word >> 10 & 0x3FF), Double(word & 0x3FF)) / 1023
            default:
                return SIMD3(Double(word >> 16 & 0xFF), Double(word >> 8 & 0xFF), Double(word & 0xFF)) / 255
            }
        }

        /// Decoded with the color the plan tagged the drawable with, as the compositor would.
        func light(_ color: OutputColor) -> LightImage {
            let toXYZ = ColorMath.toXYZ(color.primaries)
            var image = LightImage(size: size)
            for y in 0..<size.height {
                for x in 0..<size.width {
                    let code = signal(x: x, y: y)
                    let transfer = color.transfer
                    image[x, y] = toXYZ * SIMD3(
                        ColorMath.linear(code.x, transfer), ColorMath.linear(code.y, transfer), ColorMath.linear(code.z, transfer)
                    )
                }
            }
            return image
        }
    }

    struct Result {
        /// Why the player stopped; `nil` if the frame was drawn.
        var failure: String?
        var video: PlayerStatistics.Video?
        var components = ActiveComponents()
        var drawable: Drawable?
        var presentedPTS: MediaTime?
    }

    /// Latest presentation, written on a Metal thread.
    private final class Presentations: Sendable {
        let count = Atomic<Int>(0)
        let pts = Atomic<Int64>(-1)

        func record(_ presentation: OffscreenPresentation) {
            pts.store(presentation.frame.pts.nanoseconds, ordering: .relaxed)
            count.wrappingAdd(1, ordering: .releasing)
        }
    }

    static func run(_ url: URL, size: PixelSize, frame: Int, frameRate: Int) async -> Result {
        let session: Session
        do {
            session = try Session(size: size)
        } catch {
            return Result(failure: "player: \(error)")
        }
        var result = Result()
        result.failure = await session.show(url, frame: MediaTime(value: Int64(frame), timescale: Int32(frameRate)))
        result.presentedPTS = MediaTime(nanoseconds: session.presentations.pts.load(ordering: .relaxed))
        let statistics = session.player.api.statistics
        result.video = statistics.video
        result.components = statistics.components
        if let output = statistics.video?.output, let format = DisplayPixelFormat(rawValue: output.pixelFormat),
           let object = session.surface.presenter?.lastSurface, let ioSurface = object as? IOSurface {
            result.drawable = read(ioSurface, format: format)
        }
        await session.player.shutdown()
        return result
    }

    /// A player presenting on an offscreen surface, and what it reported.
    @MainActor
    private final class Session {
        let player: FlowPlayer
        let presentations = Presentations()
        let surface: OffscreenSurface
        private var failure: PlayerError?
        private var restarts = 0
        private var token: ObserverToken?
        private let timeout: Duration = .seconds(10)

        init(size: PixelSize) throws {
            player = try FlowPlayer(modules: FlowModules.all)
            // After the modules, so `metal.layer` declines the offscreen surface first.
            player.register(OffscreenPresenterFactory())
            let presentations = presentations
            surface = OffscreenSurface(size: size) { presentations.record($0) }
            token = player.api.onEvent { [weak self] event in
                switch event {
                case .endFile(.error(let error)): self?.failure = error
                case .playbackRestart: self?.restarts += 1
                default: break
                }
            }
        }

        private var presented: Int { presentations.count.load(ordering: .acquiring) }

        /// Loads paused and seeks exactly to `frame`; the reason it failed, or `nil` once `frame` is presented.
        func show(_ url: URL, frame target: MediaTime) async -> String? {
            do {
                try player.api.set(.audioMute, to: true)
                try await player.attach(surface.presentationSurface)
                try await player.api.execute(.load, LoadRequest(url, paused: true))
            } catch {
                return reason("load", "\(error)")
            }
            guard await wait({ $0.restarts > 0 && $0.presented > 0 }) else { return reason("load") }
            let before = presented
            do {
                try await player.api.execute(.seek, SeekRequest(to: target, mode: .exact))
            } catch {
                return reason("seek", "\(error)")
            }
            let shown = await wait { session in
                session.presented > before && abs(session.presentations.pts.load(ordering: .relaxed) - target.nanoseconds) < 1_000_000
            }
            guard shown else {
                let last = Double(presentations.pts.load(ordering: .relaxed)) / 1e9
                return reason("seek", "no frame at \(target.seconds) s (last presented \(last) s)")
            }
            // Lets a frame the GPU is still finishing, if any, complete before the read.
            try? await Task.sleep(for: .milliseconds(50))
            return nil
        }

        private func reason(_ stage: String, _ detail: String? = nil) -> String {
            "\(stage): \(failure.map { "\($0.code.rawValue): \($0.detail)" } ?? detail ?? "timed out")"
        }

        private func wait(_ condition: (Session) -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition(self) {
                if failure != nil || ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return true
        }
    }

    private static func read(_ surface: IOSurface, format: DisplayPixelFormat) -> Drawable {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let size = PixelSize(width: surface.width, height: surface.height)
        var words = [UInt32](repeating: 0, count: size.width * size.height)
        for y in 0..<size.height {
            let row = surface.baseAddress.advanced(by: y * surface.bytesPerRow)
            for x in 0..<size.width {
                words[y * size.width + x] = row.load(fromByteOffset: x * 4, as: UInt32.self)
            }
        }
        return Drawable(size: size, format: format, words: words)
    }
}
