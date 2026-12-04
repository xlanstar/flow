import FlowPlayerAPI

// The Video page: `render.*` choices and `video.sync` written to settings.json; `render.*` offered from the player's
// lists of the modules' nodes (`render.scalers`, `render.tonemappers`, `render.ditherers`), which settings.json cannot tell.
extension SettingsModel {
    /// `render.scale`.
    var scaler: String {
        get { string(PropertyKey<String>.renderScale.name) }
        set { set(PropertyKey<String>.renderScale.name, to: .string(newValue)) }
    }

    var scalerChoices: [String] {
        Self.choices(["auto", "bilinear"] + player.value(of: .renderScalers), including: scaler)
    }

    /// `render.scale-light`.
    var scaleLight: ScaleLight {
        get { ScaleLight(propertyValue: value(PropertyKey<ScaleLight>.renderScaleLight.name)) ?? .auto }
        set { set(PropertyKey<ScaleLight>.renderScaleLight.name, to: newValue.propertyValue) }
    }

    /// A module registered `render.sharpen`.
    var offersSharpening: Bool {
        descriptor(PropertyKey<Int>.renderSharpen.name) != nil
    }

    /// `render.tonemap`.
    var toneMapper: String {
        get { string(PropertyKey<String>.renderToneMap.name) }
        set { set(PropertyKey<String>.renderToneMap.name, to: .string(newValue)) }
    }

    var toneMapperChoices: [String] {
        Self.choices(["auto", "system", "bt2390"] + player.value(of: .renderToneMappers), including: toneMapper)
    }

    /// `render.dither`.
    var ditherer: String {
        get { string(PropertyKey<String>.renderDither.name) }
        set { set(PropertyKey<String>.renderDither.name, to: .string(newValue)) }
    }

    var dithererChoices: [String] {
        Self.choices(["auto", "no", "ordered"] + player.value(of: .renderDitherers), including: ditherer)
    }

    /// `video.sync`.
    var videoSync: VideoSync {
        get { VideoSync(propertyValue: value(PropertyKey<VideoSync>.videoSync.name)) ?? .displayResample }
        set { set(PropertyKey<VideoSync>.videoSync.name, to: newValue.propertyValue) }
    }

    private func string(_ name: String) -> String {
        String(propertyValue: value(name)) ?? "auto"
    }

    /// With the value in the file if it is none of them, e.g. a node of a module turned off.
    private static func choices(_ choices: [String], including value: String) -> [String] {
        choices.contains(value) ? choices : choices + [value]
    }
}
