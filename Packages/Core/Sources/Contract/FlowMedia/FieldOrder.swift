/// How a picture is shown: whole, or as two interlaced fields one after the other
/// (docs/architecture/engine.md#core-protocols).
public enum FieldOrder: UInt8, Sendable, Hashable {
    case progressive
    /// Two fields; the one holding the top line is shown first.
    case topFieldFirst
    case bottomFieldFirst
}

/// A decoded frame's fields as the bitstream signals them (docs/architecture/engine.md#core-protocols).
public struct FrameFields: Sendable, Hashable {
    public var order: FieldOrder
    /// Fields shown beyond the frame's two (FFmpeg's `repeat_pict`): 1 repeats the first field (soft telecine: MPEG-2
    /// `repeat_first_field`, H.264 `pic_struct` 5 and 6), 2 shows the frame twice, 4 three times. The frame's duration
    /// already includes them.
    public var repeatedFields: UInt8

    public init(order: FieldOrder, repeatedFields: UInt8 = 0) {
        self.order = order
        self.repeatedFields = repeatedFields
    }

    public static let progressive = FrameFields(order: .progressive)
}
