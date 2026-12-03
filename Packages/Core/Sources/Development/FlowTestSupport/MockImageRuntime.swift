import FlowMedia
public import FlowModuleAPI
import Foundation
public import Synchronization

/// `ImageRuntime` without a GPU: each render returns a new placeholder image of the plan's output size.
public final class MockImageRuntime: ImageRuntime {
    public let id: RuntimeID
    public let acceptedPixelFormats: Set<VideoPixelFormat>
    /// Renderers made and not yet released.
    public let liveRenderers = Atomic<Int>(0)
    /// `render` calls started.
    public let renders = Atomic<Int>(0)
    /// While set, `render` waits, so a test can queue requests behind one in progress.
    public let holds = Atomic<Bool>(false)
    /// Plans rendered, in order.
    public let plans = Mutex<[DisplayPlan]>([])

    public init(id: String = "mock-image", acceptedPixelFormats: Set<VideoPixelFormat> = Set(VideoPixelFormat.allCases)) {
        self.id = RuntimeID(id)
        self.acceptedPixelFormats = acceptedPixelFormats
    }

    public func makeImageRenderer() throws -> any ImageRenderer {
        MockImageRenderer(runtime: self)
    }
}

final class MockImageRenderer: ImageRenderer {
    private let runtime: MockImageRuntime

    init(runtime: MockImageRuntime) {
        self.runtime = runtime
        runtime.liveRenderers.wrappingAdd(1, ordering: .relaxed)
    }

    deinit {
        runtime.liveRenderers.wrappingSubtract(1, ordering: .relaxed)
    }

    func render(_ frame: VideoFrame, plan: DisplayPlan) throws -> RenderedImage {
        runtime.renders.wrappingAdd(1, ordering: .relaxed)
        runtime.plans.withLock { $0.append(plan) }
        while runtime.holds.load(ordering: .relaxed) {
            usleep(1000)
        }
        let size = plan.output.size
        return RenderedImage(contents: NSObject(), size: size, byteCount: size.area * 4)
    }
}
