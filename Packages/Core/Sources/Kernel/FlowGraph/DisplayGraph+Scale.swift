import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI

extension DisplayGraph {
    /// Steps from the `main` picture through the `scaled` hook (docs/architecture/rendering.md#built-in-steps): a `scale`
    /// node replaces the bilinear resampling, in the light `render.scale-light` picks, with the `linear`, `sigmoid`, and
    /// `pre-kernel` hooks before it and `post-kernel` after; the `scale` step then only rotates and places its output,
    /// 1:1, or, for a sampler, runs it as its filter. Returns the light the `scaled` nodes see, which the caller undoes before the output.
    static func scale(
        into builder: inout StepBuilder,
        input: DisplayGraphInput,
        transfer: TransferCharacteristics,
        supportedSteps: SupportedSteps
    ) -> ScaleLight {
        var light = ScaleLight.gamma
        let scaledSize = builder.scheduler.scaledSize
        if builder.spec.texture.size == scaledSize, builder.spec.transform == .identity {
            builder.leaveOut(.scale, reason: "nothing to scale")
        } else if builder.scheduler.offersScaler {
            light = scaleLight(input.options.scaleLight, from: builder.spec.texture.size, to: scaledSize, transfer: transfer)
        }
        // A light without all its steps is left out: the scaler resamples in gamma.
        if light != .gamma, let missing = steps(of: light).first(where: { !supportedSteps.contains($0) }) {
            builder.leaveOut(.linear, reason: "the runtime has no \(missing)")
            builder.leaveOut(.sigmoid, reason: "the runtime has no \(missing)")
            light = .gamma
        }
        if light != .gamma {
            builder.append(LogicalStep(
                operation: .linearize(.init(transfer: transfer)),
                size: builder.spec.texture.size,
                transform: builder.spec.transform
            ))
            builder.hook(.linear, space: .linearRGB)
        }
        if light == .sigmoid {
            builder.append(LogicalStep(
                operation: .sigmoidize(.standard),
                size: builder.spec.texture.size,
                transform: builder.spec.transform
            ))
            builder.hook(.sigmoid, space: nil)
        }
        let lightSpace: NodeColorSpace? = switch light {
        case .gamma, .auto: .nonlinearRGB
        case .linear: .linearRGB
        case .sigmoid: nil
        }
        builder.hook(.preKernel, space: lightSpace)
        builder.hook(.scale, space: lightSpace)
        // Bilinear joins the first pass's fetch only in the source's light, before any light step; a sampler starts a
        // pass that reads the picture at its hook (docs/architecture/rendering.md#pass-splitting).
        builder.append(LogicalStep(operation: .scale(sampler: builder.scaleSampler), size: input.outputSize))
        builder.spec = NodeSpec(texture: TextureSpec(size: input.outputSize, pixelFormat: intermediateFormat))
        builder.hook(.postKernel, space: lightSpace)
        if light == .sigmoid {
            builder.append(LogicalStep(operation: .unsigmoidize(.standard), size: input.outputSize))
        }
        builder.hook(.scaled, space: light == .gamma ? .nonlinearRGB : .linearRGB)
        return light
    }

    /// The steps into `light` and back.
    static func steps(of light: ScaleLight) -> [DisplayStep.Kind] {
        switch light {
        case .gamma, .auto: []
        case .linear: [.linearize, .delinearize]
        case .sigmoid: [.linearize, .sigmoidize, .unsigmoidize, .delinearize]
        }
    }

    /// The light a `scale` node resamples `from` → `to` in (docs/architecture/rendering.md#built-in-steps): `auto` as mpv,
    /// sigmoid up and linear down; PQ and HLG in gamma, as libplacebo, since linear light rings on their highlights and
    /// sigmoid holds only [0, 1]; explicit sigmoid there is linear.
    static func scaleLight(_ setting: ScaleLight, from: PixelSize, to: PixelSize, transfer: TransferCharacteristics) -> ScaleLight {
        switch setting {
        case .auto:
            guard !transfer.isHDR else { return .gamma }
            if to.width < from.width || to.height < from.height { return .linear }
            return to == from ? .gamma : .sigmoid
        case .sigmoid: return transfer.isHDR ? .linear : .sigmoid
        case .linear, .gamma: return setting
        }
    }
}
