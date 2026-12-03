import FlowMedia
import FlowModuleAPI
import FlowShaderABI

/// `FlowFrameInfo` of each frame a pipeline draws: sizes and transfer from the plan, the frame counted, a new random value.
struct NodeFrameInfo {
    private var info: FlowFrameInfo
    /// xorshift64.
    private var state: UInt64 = 0x9E37_79B9_7F4A_7C15

    init(_ plan: DisplayPlan) {
        let source = plan.source.size, video = plan.geometry.destination
        info = FlowFrameInfo(
            size: SIMD4(Float(source.width), Float(source.height), Float(video.width), Float(video.height)),
            textureOffset: .zero,
            frame: 0,
            random: 0,
            transfer: KernelTransfer(plan.source.color.transfer).constant
        )
    }

    /// This frame's, counting it.
    mutating func next() -> FlowFrameInfo {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        // The top 24 bits: every value a Float holds exactly in [0, 1).
        info.random = Float(state >> 40) / Float(1 << 24)
        defer { info.frame &+= 1 }
        return info
    }
}
