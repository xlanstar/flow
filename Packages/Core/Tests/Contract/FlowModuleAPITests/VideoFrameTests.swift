import FlowMedia
import FlowModuleAPI
import Testing

struct VideoFrameTests {
    /// `FrameQueue` copies every frame; the field order fits the padding instead of adding a word.
    @Test func packsIntoSevenWords() {
        #expect(MemoryLayout<VideoFrame>.stride == 56)
        #expect(MemoryLayout<FrameFields>.size == 2)
    }
}
