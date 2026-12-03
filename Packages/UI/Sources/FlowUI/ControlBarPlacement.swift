import CoreGraphics

/// Where the user dragged the control bar, as fractions of the room it can move in.
///
/// Fractions instead of points keep the bar at the same relative place when the window resizes to a new video.
struct ControlBarPlacement: Equatable {
    /// 0 is the leading edge, 1 the trailing edge.
    var x: Double
    /// 0 is the top, 1 the bottom.
    var y: Double

    /// Bottom center.
    static let standard = Self(x: 0.5, y: 1)
    /// The app's defaults key; the settings window resets it too.
    static let storageKey = "ControlBarPlacement"

    init(x: Double, y: Double) {
        self.x = min(max(x, 0), 1)
        self.y = min(max(y, 0), 1)
    }

    /// Offset from the bottom center; `room` is the container size minus the bar's.
    func offset(in room: CGSize) -> CGSize {
        CGSize(width: (x - 0.5) * room.width, height: (y - 1) * room.height)
    }

    /// The placement after dragging by `translation`, kept inside `room`.
    func moved(by translation: CGSize, in room: CGSize) -> Self {
        let offset = offset(in: room)
        // An axis without room keeps its fraction, so a narrow window does not forget the position.
        return Self(
            x: room.width > 0 ? 0.5 + (offset.width + translation.width) / room.width : x,
            y: room.height > 0 ? 1 + (offset.height + translation.height) / room.height : y
        )
    }
}

// `@AppStorage` saves it as "x,y".
extension ControlBarPlacement: RawRepresentable {
    init?(rawValue: String) {
        let parts = rawValue.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2, parts.allSatisfy(\.isFinite) else { return nil }
        self.init(x: parts[0], y: parts[1])
    }

    var rawValue: String { "\(x),\(y)" }
}
