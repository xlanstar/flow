/// Integer pixel dimensions.
public struct PixelSize: Sendable, Hashable, CustomStringConvertible {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public static let zero = PixelSize(width: 0, height: 0)

    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public var area: Int { width * height }
    public var description: String { "\(width)x\(height)" }
}

/// Integer pixel rectangle; origin at the top-left.
public struct PixelRect: Sendable, Equatable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var size: PixelSize { PixelSize(width: width, height: height) }
}

/// Clockwise rotation in 90° steps.
public enum Rotation: Int, Sendable, Hashable, CaseIterable {
    case none = 0
    case clockwise90 = 90
    case clockwise180 = 180
    case clockwise270 = 270

    /// `nil` unless `degrees` is a multiple of 90; negative angles are counter-clockwise.
    public init?(degrees: Int) {
        guard degrees % 90 == 0 else { return nil }
        self.init(rawValue: ((degrees % 360) + 360) % 360)
    }

    public var degrees: Int { rawValue }

    /// Whether width and height swap.
    public var isQuarterTurn: Bool { self == .clockwise90 || self == .clockwise270 }

    /// `self` followed by `other`.
    public func adding(_ other: Rotation) -> Rotation {
        // swiftlint:disable:next force_unwrapping - A sum of quarter turns mod 360 is always a case.
        Rotation(rawValue: (rawValue + other.rawValue) % 360)!
    }
}

/// Pixel (sample) aspect ratio: displayed width of one stored pixel ÷ its height.
public struct PixelAspectRatio: Sendable, Equatable {
    public var numerator: Int32
    public var denominator: Int32

    public init(_ numerator: Int32, _ denominator: Int32) {
        precondition(numerator > 0 && denominator > 0, "PixelAspectRatio must be positive")
        self.numerator = numerator
        self.denominator = denominator
    }

    public static let square = PixelAspectRatio(1, 1)
}

/// How stored pixels map to the displayed picture (docs/architecture/engine.md#core-protocols).
///
/// Pixels stay in storage orientation; the Display Graph `scale` step applies this.
/// Order: horizontal mirror, then clockwise rotation; the pixel aspect ratio stretches stored width.
public struct FrameGeometry: Sendable, Equatable {
    public var rotation: Rotation
    /// Horizontal flip of the stored picture, applied before `rotation`.
    public var mirrored: Bool
    public var pixelAspectRatio: PixelAspectRatio

    public init(rotation: Rotation = .none, mirrored: Bool = false, pixelAspectRatio: PixelAspectRatio = .square) {
        self.rotation = rotation
        self.mirrored = mirrored
        self.pixelAspectRatio = pixelAspectRatio
    }

    public static let identity = FrameGeometry()

    /// Displayed size of a stored picture: PAR applied to the width, then rotated.
    public func displaySize(for storage: PixelSize) -> PixelSize {
        let par = pixelAspectRatio
        let width = (Int64(storage.width) * Int64(par.numerator) * 2 + Int64(par.denominator)) / (Int64(par.denominator) * 2)
        let upright = PixelSize(width: Int(width), height: storage.height)
        return rotation.isQuarterTurn ? PixelSize(width: upright.height, height: upright.width) : upright
    }

    /// Additional rotation, e.g. the `video.rotate` property.
    public func rotated(by extra: Rotation) -> FrameGeometry {
        var result = self
        result.rotation = rotation.adding(extra)
        return result
    }
}
