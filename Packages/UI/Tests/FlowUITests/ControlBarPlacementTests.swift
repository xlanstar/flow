@testable import FlowUI
import CoreGraphics
import Testing

struct ControlBarPlacementTests {
    static let room = CGSize(width: 200, height: 400)

    @Test func standardSitsAtBottomCenter() {
        #expect(ControlBarPlacement.standard.offset(in: Self.room) == .zero)
    }

    @Test func dragMovesAndStaysInside() {
        let moved = ControlBarPlacement.standard.moved(by: CGSize(width: 50, height: -100), in: Self.room)
        #expect(moved == ControlBarPlacement(x: 0.75, y: 0.75))
        #expect(moved.offset(in: Self.room) == CGSize(width: 50, height: -100))

        let clamped = moved.moved(by: CGSize(width: 1000, height: -1000), in: Self.room)
        #expect(clamped == ControlBarPlacement(x: 1, y: 0))
        #expect(clamped.offset(in: Self.room) == CGSize(width: 100, height: -400))
    }

    @Test func resizeKeepsRelativePlace() {
        let placement = ControlBarPlacement(x: 0.25, y: 0.5)
        #expect(placement.offset(in: CGSize(width: 400, height: 800)) == CGSize(width: -100, height: -400))
    }

    @Test func axisWithoutRoomKeepsFraction() {
        let placement = ControlBarPlacement(x: 0.25, y: 0.5)
        let moved = placement.moved(by: CGSize(width: 30, height: 40), in: CGSize(width: 0, height: 400))
        #expect(moved == ControlBarPlacement(x: 0.25, y: 0.6))
    }

    @Test(arguments: ["", "0.5", "a,b", "nan,1", "0.5,1,2"])
    func rejectsMalformedRawValue(_ raw: String) {
        #expect(ControlBarPlacement(rawValue: raw) == nil)
    }

    @Test func rawValueRoundTripsAndClamps() {
        let placement = ControlBarPlacement(x: 0.3, y: 0.8)
        #expect(ControlBarPlacement(rawValue: placement.rawValue) == placement)
        #expect(ControlBarPlacement(rawValue: "-1,2") == ControlBarPlacement(x: 0, y: 1))
    }
}
