import Darwin
public import FlowMedia
import FlowModuleAPI
public import FlowPlayerAPI

/// The user's properties the Display Graph depends on (docs/architecture/rendering.md#compilation), apart from the media and
/// the target; the player's and thumbnails' are the same type.
public struct RenderOptions: Sendable, Hashable {
    /// `video.rotate`.
    public var rotation: Rotation
    /// `video.brightness`, `video.contrast`, `video.saturation`, `video.gamma`.
    public var adjustment: UserColorAdjustment
    /// `render.scale`.
    public var scaler: ScalerChoice
    /// `render.scale-light`.
    public var scaleLight: ScaleLight
    /// `render.tonemap`.
    public var toneMapper: ToneMapChoice
    /// `render.dither`.
    public var dither: DitherChoice

    public init(
        rotation: Rotation = .none,
        adjustment: UserColorAdjustment = .neutral,
        scaler: ScalerChoice = .auto,
        scaleLight: ScaleLight = .auto,
        toneMapper: ToneMapChoice = .auto,
        dither: DitherChoice = .auto
    ) {
        self.rotation = rotation
        self.adjustment = adjustment
        self.scaler = scaler
        self.scaleLight = scaleLight
        self.toneMapper = toneMapper
        self.dither = dither
    }
}

/// The user's color adjustments, each -100...100 with 0 neutral (mpv `brightness`, `contrast`, `saturation`, `gamma`).
public struct UserColorAdjustment: Sendable, Hashable {
    public var brightness: Int
    public var contrast: Int
    public var saturation: Int
    public var gamma: Int

    public init(brightness: Int = 0, contrast: Int = 0, saturation: Int = 0, gamma: Int = 0) {
        self.brightness = brightness
        self.contrast = contrast
        self.saturation = saturation
        self.gamma = gamma
    }

    public static let neutral = Self()

    /// mpv's mapping (`mp_csp_copy_equalizer_values`): gains 1 + v/100, offset v/100, gamma 8^(v/100).
    func operation(transfer: TransferCharacteristics) -> DisplayStep.ColorAdjust {
        DisplayStep.ColorAdjust(
            transfer: transfer,
            saturation: Double(saturation + 100) / 100,
            contrast: Double(contrast + 100) / 100,
            brightness: Double(brightness) / 100,
            gamma: pow(8, Double(gamma) / 100)
        )
    }
}
