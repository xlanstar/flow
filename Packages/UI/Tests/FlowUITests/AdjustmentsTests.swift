@testable import FlowUI
import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

/// The adjustments panel (UI-04): slider values written to the properties, reset to the defaults.
@MainActor
struct AdjustmentsTests {
    @Test func colorSlidersWriteWholeSteps() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        let names = PlayerModel.colorAdjustments.map(\.name)
        #expect(!model.isAdjusted(names))
        model.setAdjustment(.videoBrightness, to: 12.6)
        #expect(engine.player.value(of: .videoBrightness) == 13)
        #expect(model.adjustment(.videoBrightness) == 13)
        model.setAdjustment(.videoGamma, to: -250)
        #expect(engine.player.value(of: .videoGamma) == -100, "Clamped by the property")
        #expect(model.isAdjusted(names))
        model.reset(names)
        #expect(engine.player.value(of: .videoBrightness) == 0)
        #expect(engine.player.value(of: .videoGamma) == 0)
        #expect(!model.isAdjusted(names))
    }

    @Test func rotationResetsToZero() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        let names = [PropertyKey<Int>.videoRotate.name]
        #expect(!model.isAdjusted(names))
        model.rotation = 270
        #expect(engine.player.value(of: .videoRotate) == 270)
        #expect(model.isAdjusted(names))
        model.reset(names)
        #expect(model.rotation == 0)
        #expect(!model.isAdjusted(names))
    }

    @Test func subtitleAdjustmentsResetToTheirDefaults() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        let names = PlayerModel.subtitleAdjustments
        #expect(!model.isAdjusted(names))
        model.subtitleDelay = -0.5
        model.subtitleScale = 1.2649
        model.subtitlePosition = 89.6
        #expect(engine.player.value(of: .subDelay) == -0.5)
        #expect(engine.player.value(of: .subScale) == 1.25)
        #expect(engine.player.value(of: .subPos) == 90)
        #expect(model.isAdjusted(names))
        model.reset(names)
        #expect(engine.player.value(of: .subDelay) == 0)
        #expect(engine.player.value(of: .subScale) == 1)
        #expect(engine.player.value(of: .subPos) == 100)
        #expect(!model.isAdjusted(names))
    }

    /// Stopping hides the controls with the media, so the panel closes with them.
    @Test func stopClosesThePanel() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        model.isShowingAdjustments = true
        engine.stop()
        #expect(!model.isShowingAdjustments)
    }

    /// The modules' scalers follow `auto` and `bilinear`; sharpening shows once a module registers it.
    @Test func scalingChoicesAndReset() async throws {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        engine.player.publish(.renderScalers, ["lanczos", "mitchell"])
        #expect(model.scalerChoices == ["auto", "bilinear", "lanczos", "mitchell"])
        #expect(!model.offersSharpening)
        let registrar = engine.player.makeRegistrar(owner: "effects")
        try registrar.register(PropertyDescriptor(.renderSharpen, default: 0, savable: true, summary: "Sharpening.") { min(max($0, 0), 100) })
        #expect(model.offersSharpening)

        let names = PlayerModel.scalingAdjustments
        #expect(!model.isAdjusted(names))
        model.scaler = "mitchell"
        model.scaleLight = .linear
        model.sharpening = 40.4
        #expect(engine.player.value(of: .renderScale) == "mitchell")
        #expect(engine.player.value(of: .renderScaleLight) == .linear)
        #expect(engine.player.value(of: .renderSharpen) == 40)
        #expect(model.isAdjusted(names))
        model.reset(names)
        #expect(engine.player.value(of: .renderScale) == "bilinear")
        #expect(engine.player.value(of: .renderScaleLight) == .auto)
        #expect(engine.player.value(of: .renderSharpen) == 0)

        // A scaler no module offers stays selectable while it is set.
        engine.player.publish(.renderScalers, [])
        model.scaler = "spline36"
        #expect(model.scalerChoices == ["auto", "bilinear", "spline36"])
    }
}
