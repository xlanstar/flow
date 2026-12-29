import FlowDiagnostics
import FlowPlayerAPI
import os

// The adjustments panel (UI-04): color and subtitle properties as slider values; changes last until Flow quits, as
// from the keys (docs/settings.md#playback-properties).
extension PlayerModel {
    static let colorAdjustments: [PropertyKey<Int>] = [.videoBrightness, .videoContrast, .videoSaturation, .videoGamma]
    static let subtitleAdjustments = [PropertyKey<Double>.subDelay.name, PropertyKey<Double>.subScale.name, PropertyKey<Int>.subPos.name]
    static let scalingAdjustments = [PropertyKey<String>.renderScale.name, PropertyKey<ScaleLight>.renderScaleLight.name, PropertyKey<Int>.renderSharpen.name]

    /// The media has video: color adjustments apply.
    var hasVideo: Bool { player.value(of: .videoDisplaySize) != nil }

    /// A color adjustment, -100...100, as a slider value; set in whole steps.
    func adjustment(_ key: PropertyKey<Int>) -> Double {
        Double(player.value(of: key))
    }

    func setAdjustment(_ key: PropertyKey<Int>, to value: Double) {
        set(key, to: Int(value.rounded()))
    }

    /// `video.rotate`, clockwise degrees: 0, 90, 180, or 270.
    var rotation: Int {
        get { player.value(of: .videoRotate) }
        set { set(.videoRotate, to: newValue) }
    }

    /// `sub.delay` in seconds.
    var subtitleDelay: Double {
        get { player.value(of: .subDelay) }
        set { set(.subDelay, to: newValue) }
    }

    /// `sub.scale`; set in steps of 5%.
    var subtitleScale: Double {
        get { player.value(of: .subScale) }
        set { set(.subScale, to: (newValue * 20).rounded() / 20) }
    }

    /// `sub.pos` as a slider value; set in whole steps.
    var subtitlePosition: Double {
        get { Double(player.value(of: .subPos)) }
        set { set(.subPos, to: Int(newValue.rounded())) }
    }

    /// `render.scale`: `auto`, `bilinear`, or an id of `scalers`.
    var scaler: String {
        get { player.value(of: .renderScale) }
        set { set(.renderScale, to: newValue) }
    }

    /// What `scaler` takes: `auto`, `bilinear`, the modules' scalers, and the current value if it is none of them.
    var scalerChoices: [String] {
        let choices = ["auto", "bilinear"] + player.value(of: .renderScalers)
        return choices.contains(scaler) ? choices : choices + [scaler]
    }

    var scaleLight: ScaleLight {
        get { player.value(of: .renderScaleLight) }
        set { set(.renderScaleLight, to: newValue) }
    }

    /// A module registered `render.sharpen`.
    var offersSharpening: Bool {
        player.properties.contains { $0.name == PropertyKey<Int>.renderSharpen.name }
    }

    /// `render.sharpen` as a slider value; set in whole steps.
    var sharpening: Double {
        get { Double(player.value(of: .renderSharpen)) }
        set { set(.renderSharpen, to: Int(newValue.rounded())) }
    }

    /// Whether any of the properties `names` differs from its default.
    func isAdjusted(_ names: [String]) -> Bool {
        names.contains { player.value(ofProperty: $0) != defaultValue(of: $0) }
    }

    /// Sets the properties `names` back to their defaults.
    func reset(_ names: [String]) {
        for name in names {
            guard let value = defaultValue(of: name), player.value(ofProperty: name) != value else { continue }
            do {
                try player.set(property: name, to: value)
            } catch {
                Self.log.failure(.error, "reset \(name) failed", error)
            }
        }
    }

    private func defaultValue(of name: String) -> PropertyValue? {
        player.properties.first { $0.name == name }?.defaultValue.propertyValue
    }
}
