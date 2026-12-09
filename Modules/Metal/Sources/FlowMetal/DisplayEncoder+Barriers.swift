import FlowModuleAPI
import Metal

/// What a pass of `DisplayEncoder` reads and writes that a pass of the same frame may write: decoded planes and
/// overlays, which none writes, are left out.
struct PassAccess: Equatable {
    enum Memory: Equatable {
        case target
        /// Bytes of the heap a texture occupies, which an aliased texture shares.
        case heap(Range<Int>)

        func overlaps(_ other: Self) -> Bool {
            switch (self, other) {
            case (.target, .target): true
            case (.heap(let range), .heap(let other)): range.overlaps(other)
            default: false
            }
        }
    }

    var reads: [Memory]
    var writes: [Memory]
}

extension DisplayEncoder {
    /// Whether each pass waits for the passes before it (docs/architecture/rendering.md#displayruntime): only if it
    /// reads memory one written since the last barrier wrote, or writes memory one read or wrote; passes in between run
    /// concurrently. Never the first.
    static func barriers(_ passes: [PassAccess]) -> [Bool] {
        var barriers: [Bool] = []
        var reads: [PassAccess.Memory] = []
        var writes: [PassAccess.Memory] = []
        for pass in passes {
            let waits = pass.reads.contains { read in writes.contains(where: read.overlaps) }
                || pass.writes.contains { write in (reads + writes).contains(where: write.overlaps) }
            if waits {
                reads = []
                writes = []
            }
            barriers.append(waits)
            reads += pass.reads
            writes += pass.writes
        }
        return barriers
    }

    /// What `pass` of `plan` reads and writes in `resources`' textures and the target.
    static func access(of pass: DisplayPass, writesOutput: Bool, in plan: DisplayPlan, resources: DisplayResources) -> PassAccess {
        func heap(_ texture: any MTLTexture) -> PassAccess.Memory {
            .heap(texture.heapOffset..<(texture.heapOffset + texture.allocatedSize))
        }
        func memory(_ texture: Texture) -> PassAccess.Memory? {
            let placed: (any MTLTexture)?
            switch texture {
            case .target: return .target
            case .source, .decoded: return nil
            case .kept: placed = resources.keptOutput
            case .table(let index): placed = resources.textures[index]
            }
            return placed.map(heap)
        }
        var reads = pass.reads.compactMap { memory(Self.texture($0, in: plan)) }
        var writes = memory(Self.texture(pass.output, in: plan)).map { [$0] } ?? []
        if writesOutput, let kept = memory(.kept) { writes.append(kept) }
        // A node reads and writes its scratch textures, whose memory other passes' textures share.
        if case .node(let node) = pass {
            let scratch = resources.scratch[node.node.index].map(heap)
            reads += scratch
            writes += scratch
        }
        return PassAccess(reads: reads, writes: writes)
    }
}
