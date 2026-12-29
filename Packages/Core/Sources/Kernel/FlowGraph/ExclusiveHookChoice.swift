import FlowModuleAPI
import FlowPlayerAPI

/// A `render.*` property's pick of what takes an exclusive hook (`Hook.isExclusive`): a node, or the runtime's fallback
/// (docs/architecture/rendering.md#hook-points).
protocol ExclusiveHookChoice {
    /// The property it is the value of.
    static var property: PropertyKey<String> { get }
    /// The nodes that may take the hook; the first of them that binds does.
    var candidates: NodeCandidates { get }
}

/// The nodes an `ExclusiveHookChoice` lets take its hook.
enum NodeCandidates: Equatable {
    /// Every node at the hook.
    case all
    /// None: the runtime's fallback, or nothing, runs.
    case none
    /// The nodes of this id.
    case only(String)

    func contains(_ id: String) -> Bool {
        switch self {
        case .all: true
        case .none: false
        case .only(let only): id == only
        }
    }
}

/// The choice `NodeScheduler` reads at an exclusive hook.
struct HookChoice {
    /// The property's name, for `SkippedNode.reason`.
    var property: String
    var candidates: NodeCandidates

    init(_ choice: some ExclusiveHookChoice) {
        property = type(of: choice).property.name
        candidates = choice.candidates
    }
}

extension RenderOptions {
    /// The choice at `hook`; `nil` where `hook` is not exclusive.
    func choice(at hook: Hook) -> HookChoice? {
        switch hook {
        case .scale: HookChoice(scaler)
        case .tonemap: HookChoice(toneMapper)
        case .dither: HookChoice(dither)
        default: nil
        }
    }
}

/// `render.scale`: what resamples the picture at the `scale` hook.
public enum ScalerChoice: Sendable, Hashable, ExclusiveHookChoice {
    /// The first `scale` node that binds, else bilinear.
    case auto
    /// The runtime's fallback.
    case bilinear
    /// The first `scale` node of this id that binds, else bilinear.
    case node(String)

    /// `render.scale`'s value.
    public init(_ value: String) {
        switch value {
        case "auto": self = .auto
        case "bilinear": self = .bilinear
        default: self = .node(value)
        }
    }

    static var property: PropertyKey<String> { .renderScale }

    var candidates: NodeCandidates {
        switch self {
        case .auto: .all
        case .bilinear: .none
        case .node(let id): .only(id)
        }
    }
}

/// `render.tonemap`: who tone maps HDR (docs/architecture/rendering.md#built-in-steps).
public enum ToneMapChoice: Sendable, Hashable, ExclusiveHookChoice {
    /// The compositor where it tone maps the source, else the graph with the first `tonemap` node that binds, else
    /// BT.2390.
    case auto
    /// The compositor; the graph's BT.2390 where it cannot.
    case system
    /// The graph, with the runtime's BT.2390 fallback.
    case bt2390
    /// The graph, with the first `tonemap` node of this id that binds, else BT.2390.
    case node(String)

    /// `render.tonemap`'s value.
    public init(_ value: String) {
        switch value {
        case "auto": self = .auto
        case "system": self = .system
        case "bt2390": self = .bt2390
        default: self = .node(value)
        }
    }

    /// Whether the compositor tone maps where it can.
    var prefersCompositor: Bool {
        self == .auto || self == .system
    }

    static var property: PropertyKey<String> { .renderToneMap }

    var candidates: NodeCandidates {
        switch self {
        case .auto: .all
        case .system, .bt2390: .none
        case .node(let id): .only(id)
        }
    }
}

/// `render.dither`: what dithers into the drawable (docs/architecture/rendering.md#built-in-steps).
public enum DitherChoice: Sendable, Hashable, ExclusiveHookChoice {
    /// Where the drawable has less precision than the picture: the first `dither` node that binds, else ordered.
    case auto
    /// Never.
    case no
    /// Into any fixed-point drawable, with the runtime's ordered dither.
    case ordered
    /// Into any fixed-point drawable, with the first `dither` node of this id that binds, else ordered.
    case node(String)

    /// `render.dither`'s value.
    public init(_ value: String) {
        switch value {
        case "auto": self = .auto
        case "no": self = .no
        case "ordered": self = .ordered
        default: self = .node(value)
        }
    }

    static var property: PropertyKey<String> { .renderDither }

    var candidates: NodeCandidates {
        switch self {
        case .auto: .all
        case .no, .ordered: .none
        case .node(let id): .only(id)
        }
    }
}
