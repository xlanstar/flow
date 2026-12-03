import FlowModuleAPI
import Testing

struct HookTests {
    /// mpv's order (docs/architecture/rendering.md#hook-points); `allCases` lists them in it, each plane hook for every
    /// plane.
    @Test func ordersAsMPV() {
        #expect(Hook.allCases.sorted() == Hook.allCases)
        #expect(Hook.allCases.map(\.description) == [
            "plane(luma)", "plane(chroma)", "plane(alpha)", "plane(rgb)", "plane(xyz)",
            "plane-scaled(luma)", "plane-scaled(chroma)", "plane-scaled(alpha)", "plane-scaled(rgb)", "plane-scaled(xyz)",
            "native", "main", "linear", "sigmoid", "pre-kernel", "scale", "post-kernel", "scaled", "tonemap", "output", "overlay", "dither",
        ])
        #expect(Hook.allCases.filter(\.isExclusive) == [.scale, .tonemap, .dither])
    }

    @Test func namesItsPlane() {
        #expect(Hook.plane(.chroma).plane == .chroma)
        #expect(Hook.planeScaled(.alpha).plane == .alpha)
        #expect(Hook.main.plane == nil)
    }
}
