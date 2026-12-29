@_spi(Benchmark) @testable import FlowMetal
import AppKit
import FlowMedia
import FlowModuleAPI
import Foundation
import QuartzCore
import Synchronization
import Testing

/// Counts presenter callbacks.
final class RecordingClient: PresenterClient {
    let vsyncs = Atomic<Int>(0)
    let targetChanges = Atomic<Int>(0)
    let presented = Atomic<Int>(0)

    func vsync(_: VSyncTiming) { vsyncs.wrappingAdd(1, ordering: .relaxed) }
    func displayTargetDidChange() { targetChanges.wrappingAdd(1, ordering: .relaxed) }
    func frameDidPresent(_: PresentedFrame) { presented.wrappingAdd(1, ordering: .relaxed) }
}

/// A presenter from some other module.
final class ForeignPresenter: Presenter {
    var target: DisplayTarget { DisplayTarget(size: PixelSize(width: 1, height: 1), refreshRateRange: 60...60) }
    func startVSync() {}
    func stopVSync() {}
    func setFrameRateRange(_: FrameRateRange) {}
    func apply(_: DisplayPlan.Output) {}
}

extension Metal4Tests {
    @Suite("MetalLayerPresenter")
    @MainActor
    struct PresenterTests {
        @Test("Factory accepts only MetalVideoView")
        func factoryRejectsOtherSurfaces() {
            let factory = MetalLayerPresenterFactory()
            #expect(throws: MetalError.unsupportedSurface) {
                try factory.make(PresentationSurface(CAMetalLayer()), client: RecordingClient())
            }
        }

        @Test("Target follows the view size in pixels and notifies on change; drawables follow only the plan")
        func targetFollowsView() throws {
            let factory = MetalLayerPresenterFactory()
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            let client = RecordingClient()
            let presenter = try factory.make(view.presentationSurface, client: client)

            let initial = presenter.target
            #expect(!initial.size.isEmpty)
            #expect(view.metalLayer.pixelFormat == .bgra8Unorm)
            #expect(!view.metalLayer.framebufferOnly, "The compute pass writes the drawable")
            #expect(view.metalLayer.contentsGravity == .resizeAspect, "The last frame keeps its aspect ratio until the next plan draws")
            let source = PixelSize(width: 64, height: 32)
            presenter.apply(makePlan(source: source, format: .nv12, color: .bt709, output: initial.size).output)
            let drawable = view.metalLayer.drawableSize
            #expect(drawable == CGSize(width: initial.size.width, height: initial.size.height))

            let changes = client.targetChanges.load(ordering: .relaxed)
            view.setFrameSize(NSSize(width: 640, height: 360))
            #expect(presenter.target.size.width == initial.size.width * 2)
            #expect(client.targetChanges.load(ordering: .relaxed) == changes + 1)
            #expect(view.metalLayer.drawableSize == drawable, "No drawable outgrows the current plan")

            presenter.apply(makePlan(source: source, format: .nv12, color: .bt709, output: presenter.target.size).output)
            #expect(CGFloat(presenter.target.size.height) == view.metalLayer.drawableSize.height)
            #expect(client.targetChanges.load(ordering: .relaxed) == changes + 1)
        }

        @Test("SDR output: the plan's drawable format and source color space, no EDR")
        func appliesStandardOutput() throws {
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            let client = RecordingClient()
            let presenter = try MetalLayerPresenterFactory().make(view.presentationSurface, client: client)
            let color = ColorInfo(primaries: .bt2020, transfer: .bt709, matrix: .bt2020NCL, range: .limited, chromaLocation: .left)
            let plan = makePlan(
                source: PixelSize(width: 64, height: 32), format: .p010, color: color, output: presenter.target.size, outputFormat: .bgr10a2Unorm
            )

            let changes = client.targetChanges.load(ordering: .relaxed)
            presenter.apply(plan.output)

            #expect(view.metalLayer.pixelFormat == .bgr10a2Unorm)
            #expect(view.metalLayer.colorspace?.name == CGColorSpace.itur_2020)
            #expect(!view.metalLayer.wantsExtendedDynamicRangeContent)
            #expect(view.metalLayer.edrMetadata == nil)
            #expect(view.metalLayer.toneMapMode == .never)
            // The target describes the display, so applying a plan never feeds back into recompiling.
            #expect(client.targetChanges.load(ordering: .relaxed) == changes)
        }

        @Test("HDR output on an EDR display: PQ color space, EDR on, metadata for compositor tone mapping")
        func appliesHighDynamicRangeOutput() throws {
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            let presenter = try MetalLayerPresenterFactory().make(view.presentationSurface, client: RecordingClient())
            let color = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft)
            let output = OutputColor(
                primaries: .bt2020, transfer: .smpte2084, dynamicRange: .extended, toneMapping: .compositor(HDRMetadata())
            )
            let plan = makePlan(
                source: PixelSize(width: 64, height: 32), format: .p010, color: color, output: presenter.target.size,
                outputFormat: .rgb10a2Unorm, outputColor: output
            )

            presenter.apply(plan.output)

            #expect(view.metalLayer.pixelFormat == .rgb10a2Unorm)
            #expect(view.metalLayer.colorspace?.name == CGColorSpace.itur_2100_PQ)
            #expect(view.metalLayer.wantsExtendedDynamicRangeContent)
            #expect(view.metalLayer.edrMetadata != nil)
            #expect(view.metalLayer.toneMapMode == .automatic)
        }

        @Test("Graph tone mapping: extended linear Display P3 in half floats, no compositor tone mapping, headroom tagged")
        func appliesExtendedLinearOutput() throws {
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            let client = RecordingClient()
            let made = try MetalLayerPresenterFactory().make(view.presentationSurface, client: client)
            let presenter = try #require(made as? MetalLayerPresenter)
            let size = CGSize(width: 320, height: 180)
            presenter.viewGeometryDidChange(pixelSize: size, scale: 1, refreshRates: 60...60, headroom: 16, currentHeadroom: 4)
            let color = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft)
            let output = OutputColor(primaries: .smpte432, transfer: .linear, dynamicRange: .extended)
            let plan = makePlan(
                source: PixelSize(width: 64, height: 32), format: .p010, color: color, output: presenter.target.size,
                outputFormat: .rgba16Float, outputColor: output
            )

            presenter.apply(plan.output)

            #expect(view.metalLayer.pixelFormat == .rgba16Float)
            #expect(view.metalLayer.colorspace?.name == CGColorSpace.extendedLinearDisplayP3)
            #expect(view.metalLayer.wantsExtendedDynamicRangeContent)
            #expect(view.metalLayer.edrMetadata == nil)
            #expect(view.metalLayer.toneMapMode == .never)
            #expect(view.metalLayer.contentsHeadroom == 4)

            // The current headroom follows brightness: tagged anew, and the core told so it draws again while paused.
            let changes = client.targetChanges.load(ordering: .relaxed)
            presenter.viewGeometryDidChange(pixelSize: size, scale: 1, refreshRates: 60...60, headroom: 16, currentHeadroom: 2)
            #expect(view.metalLayer.contentsHeadroom == 2)
            #expect(client.targetChanges.load(ordering: .relaxed) == changes + 1)
            #expect(presenter.target.headroom == 16)

            presenter.apply(DisplayPlan.Output(size: plan.output.size, pixelFormat: .bgra8Unorm, color: OutputColor(primaries: .bt709, transfer: .bt709)))
            #expect(view.metalLayer.contentsHeadroom == 0)
            presenter.viewGeometryDidChange(pixelSize: size, scale: 1, refreshRates: 60...60, headroom: 16, currentHeadroom: 3)
            #expect(client.targetChanges.load(ordering: .relaxed) == changes + 1, "Without graph tone mapping the current headroom changes nothing")
        }

        @Test("Screen EDR headroom reaches the target")
        func headroomReachesTarget() throws {
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            let client = RecordingClient()
            let made = try MetalLayerPresenterFactory().make(view.presentationSurface, client: client)
            let presenter = try #require(made as? MetalLayerPresenter)
            let size = CGSize(width: 320, height: 180)

            presenter.viewGeometryDidChange(pixelSize: size, scale: 1, refreshRates: 60...60, headroom: 1)
            let changes = client.targetChanges.load(ordering: .relaxed)
            presenter.viewGeometryDidChange(pixelSize: size, scale: 1, refreshRates: 60...60, headroom: 16)
            #expect(presenter.target.headroom == 16)
            #expect(client.targetChanges.load(ordering: .relaxed) == changes + 1)
        }

        @Test("Retina scale reaches the target and the layer")
        func scaleReachesTarget() throws {
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            let client = RecordingClient()
            let made = try MetalLayerPresenterFactory().make(view.presentationSurface, client: client)
            let presenter = try #require(made as? MetalLayerPresenter)
            let size = CGSize(width: 320, height: 180)

            presenter.viewGeometryDidChange(pixelSize: size, scale: 1, refreshRates: 60...60)
            let changes = client.targetChanges.load(ordering: .relaxed)
            presenter.viewGeometryDidChange(pixelSize: size, scale: 2, refreshRates: 60...60)
            #expect(presenter.target.scale == 2)
            #expect(view.metalLayer.contentsScale == 2)
            #expect(client.targetChanges.load(ordering: .relaxed) == changes + 1)
        }

        @Test("Screen refresh range reaches the target; the core's frame rate range is applied as given")
        func refreshRangeReachesTarget() throws {
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            let client = RecordingClient()
            let made = try MetalLayerPresenterFactory().make(view.presentationSurface, client: client)
            let presenter = try #require(made as? MetalLayerPresenter)
            let size = CGSize(width: 320, height: 180)

            let changes = client.targetChanges.load(ordering: .relaxed)
            presenter.viewGeometryDidChange(pixelSize: size, scale: 1, refreshRates: 24...120)
            #expect(presenter.target.refreshRateRange == 24...120)
            #expect(client.targetChanges.load(ordering: .relaxed) == changes + 1)

            presenter.setFrameRateRange(FrameRateRange(minimum: 23.976, maximum: 120, preferred: 23.976))
            #expect(presenter.frameRateRange.minimum == 23.976)
            #expect(presenter.frameRateRange.maximum == 120)
            #expect(presenter.frameRateRange.preferred == 23.976)
        }

        @Test("Runtime rejects presenters from other modules")
        func rejectsForeignPresenter() throws {
            let runtime = try Metal4DisplayRuntime(context: requireContext())
            #expect(runtime.accepts(ForeignPresenter()) == .rejected(reason: "not a FlowMetal presenter"))
            #expect(throws: MetalError.unsupportedPresenter) { try runtime.connect(ForeignPresenter()) }
        }

        @Test("Connecting gives the layer the runtime's device")
        func connectPreparesTheLayer() throws {
            let context = try requireContext()
            let runtime = Metal4DisplayRuntime(context: context)
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            let presenter = try MetalLayerPresenterFactory().make(view.presentationSurface, client: RecordingClient())
            #expect(view.metalLayer.device == nil, "The presenter has no GPU resources of its own")

            #expect(runtime.accepts(presenter) == .accepted)
            let connection = try connect(runtime, presenter)
            #expect(view.metalLayer.device === context.device)
            #expect(connection.surface === presenter)
        }

        @Test("Priming presents the unreported drawables once, only with a device and before any plan sets the drawable size")
        func primesBeforeThePlan() throws {
            let runtime = try Metal4DisplayRuntime(context: requireContext())
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            let presenter = try #require(try MetalLayerPresenterFactory().make(view.presentationSurface, client: RecordingClient()) as? MetalLayerPresenter)
            let size = CGSize(width: 640, height: 360)

            presenter.primeLayer(pixelSize: size)
            #expect(!presenter.isPrimed, "No drawables without a device")
            _ = try connect(runtime, presenter)
            view.setFrameSize(NSSize(width: 640, height: 360))
            #expect(!presenter.isPrimed, "Only a view in a window primes")
            presenter.primeLayer(pixelSize: .zero)
            #expect(!presenter.isPrimed)

            presenter.primeLayer(pixelSize: size)
            #expect(presenter.isPrimed)
            #expect(view.metalLayer.drawableSize == size)

            let planned = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            let planPresenter = try #require(try MetalLayerPresenterFactory().make(
                planned.presentationSurface,
                client: RecordingClient()
            ) as? MetalLayerPresenter)
            _ = try connect(runtime, planPresenter)
            let output = planPresenter.target.size
            planPresenter.apply(makePlan(source: PixelSize(width: 64, height: 32), format: .nv12, color: .bt709, output: output).output)
            planPresenter.primeLayer(pixelSize: size)
            #expect(!planPresenter.isPrimed, "After a plan, the drawables are the pipeline's")
            #expect(planned.metalLayer.drawableSize == CGSize(width: output.width, height: output.height))
        }
    }
}

@Suite("Presentation format")
struct PresentationFormatTests {
    static func output(_ primaries: ColorPrimaries, _ transfer: TransferCharacteristics, toneMapping: ToneMapping = .none) -> OutputColor {
        OutputColor(primaries: primaries, transfer: transfer, toneMapping: toneMapping)
    }

    @Test(arguments: [
        (ColorPrimaries.bt709, TransferCharacteristics.bt709, CGColorSpace.itur_709 as String),
        (.bt709, .srgb, CGColorSpace.sRGB as String),
        (.bt2020, .bt709, CGColorSpace.itur_2020 as String),
        (.bt2020, .smpte2084, CGColorSpace.itur_2100_PQ as String),
        (.bt2020, .aribStdB67, CGColorSpace.itur_2100_HLG as String),
        (.bt709, .smpte2084, CGColorSpace.itur_709_PQ as String),
        (.smpte432, .srgb, CGColorSpace.displayP3 as String),
        (.smpte432, .smpte2084, CGColorSpace.displayP3_PQ as String),
        (.smpte432, .aribStdB67, CGColorSpace.displayP3_HLG as String),
    ])
    func namedColorSpaces(primaries: ColorPrimaries, transfer: TransferCharacteristics, name: String) throws {
        #expect(try LayerFormat(Self.output(primaries, transfer)).colorSpace?.name as String? == name)
    }

    @Test(arguments: [ColorPrimaries.smpte170m, .bt470bg, .smpte432])
    func videoColorSpacesExist(primaries: ColorPrimaries) throws {
        #expect(try LayerFormat(Self.output(primaries, .bt709)).colorSpace != nil)
    }

    /// FlowGraph approximates these, so the presenter does not (docs/architecture/rendering.md#output-color).
    @Test(arguments: [
        (ColorPrimaries.smpte431, TransferCharacteristics.bt709),
        (.bt2020, .bt2020_10),
        (.smpte170m, .smpte2084),
        (.bt470bg, .srgb),
    ])
    func rejectsUnresolvedColors(primaries: ColorPrimaries, transfer: TransferCharacteristics) {
        #expect(throws: MetalError.self) { try LayerFormat(Self.output(primaries, transfer)) }
    }

    /// One color space for each color the presenters' capability lists, and none for the rest.
    @Test func expressesExactlyTheCapability() {
        for primaries in ColorPrimaries.allCases {
            for transfer in TransferCharacteristics.allCases {
                let colorSpace = (try? LayerFormat(Self.output(primaries, transfer)))?.colorSpace
                #expect((colorSpace != nil) == OutputCapability.compositor.canTag(primaries, transfer), "\(primaries) \(transfer)")
            }
        }
    }

    @Test func compositorMapsOnlyWhenAsked() {
        #expect(LayerFormat.toneMapMode(for: Self.output(.bt709, .bt709)) == .never)
        // Graph-mapped HDR must not be mapped twice.
        #expect(LayerFormat.toneMapMode(for: Self.output(.bt2020, .smpte2084)) == .never)
        #expect(LayerFormat.toneMapMode(for: Self.output(.bt2020, .smpte2084, toneMapping: .compositor(HDRMetadata()))) == .automatic)
    }

    @Test func edrMetadataOnlyWhenTheCompositorToneMaps() {
        #expect(LayerFormat.edrMetadata(for: Self.output(.bt709, .bt709)) == nil)
        // Graph-mapped HDR must not be mapped twice.
        #expect(LayerFormat.edrMetadata(for: Self.output(.bt2020, .smpte2084)) == nil)
        #expect(LayerFormat.edrMetadata(for: Self.output(.bt2020, .smpte2084, toneMapping: .compositor(HDRMetadata()))) != nil)
        #expect(LayerFormat.edrMetadata(for: Self.output(.bt2020, .aribStdB67, toneMapping: .compositor(HDRMetadata()))) != nil)
    }

    /// Same bytes x265 writes for `master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1)`.
    @Test func displayColorVolumeMatchesSEI() {
        let metadata = HDRMetadata(
            displayPrimaries: [SIMD2(0.68, 0.32), SIMD2(0.265, 0.69), SIMD2(0.15, 0.06), SIMD2(0.3127, 0.329)],
            displayLuminance: 0.0001...1000,
            maxCLL: 1000,
            maxFALL: 400
        )
        let hex = LayerFormat.displayColorVolume(metadata)?.map { String(format: "%02x", $0) }.joined()
        #expect(hex == "33c286c41d4c0bb884d03e803d1340420098968000000001")
        #expect(LayerFormat.contentLightLevelInfo(metadata) == Data([0x03, 0xE8, 0x01, 0x90]))
        // Luminance alone gets the BT.2020 primaries; nothing signaled leaves the system defaults.
        #expect(LayerFormat.displayColorVolume(HDRMetadata(displayLuminance: 0...1000))?.count == 24)
        #expect(LayerFormat.displayColorVolume(HDRMetadata()) == nil)
        #expect(LayerFormat.contentLightLevelInfo(HDRMetadata()) == nil)
    }
}
