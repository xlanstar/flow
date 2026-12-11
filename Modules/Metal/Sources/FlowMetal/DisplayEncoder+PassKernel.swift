import FlowModuleAPI

extension DisplayEncoder {
    /// What one fused pass takes from the context: its program, and the keys of its pipeline states, which link the
    /// function of `sampler` when it fetches with one.
    struct PassKernel {
        let program: DisplayProgram
        let variant: KernelVariant
        /// For frames with an overlay; `nil` without an `overlay` step.
        let overlayVariant: KernelVariant?
        /// `nodes[program.sampler]`.
        let sampler: (any Metal4SamplerNode)?

        init(_ plan: DisplayPlan, pass: FusedPass, writesOutput: Bool, nodes: [Metal4Node]) {
            program = DisplayProgram(plan, pass: pass, writesOutput: writesOutput)
            if let index = program.sampler {
                guard nodes.indices.contains(index), case .sampler(let node) = nodes[index] else {
                    preconditionFailure("Sampler fetch \(index) is a sampler of `nodes`")
                }
                sampler = node
            } else {
                sampler = nil
            }
            let key = sampler?.functionKey
            variant = program.variant(functionKey: key)
            overlayVariant = program.overlayVariant(functionKey: key)
        }

        var variants: [KernelVariant] { overlayVariant.map { [variant, $0] } ?? [variant] }
    }

    /// The fused passes `init` builds for `plan`, its passes then its `redrawPasses`, with the pipeline states each
    /// takes from the context; so whether a plan is prepared and what `init` compiles cannot drift apart. Throws what
    /// `init` throws for what this runtime cannot run (output color, foreign nodes), preparing no node.
    static func kernels(of plan: DisplayPlan, nodes: [any ShaderNode]) throws(MetalError) -> [PassKernel] {
        _ = try LayerFormat(plan.output.color)
        let nodes = try metalNodes(nodes)
        var kernels: [PassKernel] = []
        for (pass, writesOutput) in passes(of: plan) + redrawPasses(of: plan) {
            guard case .fused(let fused) = pass else { continue }
            kernels.append(PassKernel(plan, pass: fused, writesOutput: writesOutput, nodes: nodes))
        }
        return kernels
    }

    /// `plan.passes` in order, each with whether it also writes the kept `OUTPUT`.
    static func passes(of plan: DisplayPlan) -> [(pass: DisplayPass, writesOutput: Bool)] {
        plan.passes.map { ($0, plan.writesOutput && $0.overlay != nil) }
    }

    static func redrawPasses(of plan: DisplayPlan) -> [(pass: DisplayPass, writesOutput: Bool)] {
        plan.redrawPasses.map { ($0, false) }
    }
}
