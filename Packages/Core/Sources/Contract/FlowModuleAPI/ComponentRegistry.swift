public import FlowPlayerAPI

/// Registers a module's components, each kind by its own overload. Each registration throws `.revoked` once the module
/// is deactivated (docs/architecture/modules.md#module-api).
@MainActor
public protocol ComponentRegistry {
    func register(_ factory: any MediaSourceFactory) throws(RegistrationError)
    func register(_ factory: any DemuxerFactory) throws(RegistrationError)
    func register(_ factory: any VideoDecoderFactory) throws(RegistrationError)
    func register(_ factory: any AudioDecoderFactory) throws(RegistrationError)
    func register(_ factory: any SubtitleDecoderFactory) throws(RegistrationError)
    func register(_ factory: any SubtitleRendererFactory) throws(RegistrationError)
    func register(_ factory: any AudioOutputFactory) throws(RegistrationError)
    func register(_ factory: any PresenterFactory) throws(RegistrationError)
    /// Runtimes (`DisplayRuntime`, `FrameRuntime`, …), one per `RuntimeID`; throws `.duplicate` if one with the same `id`
    /// is registered.
    func register(_ runtime: any NodeRuntime) throws(RegistrationError)
    /// Display Graph nodes run at their hook while their module is active (docs/architecture/rendering.md#runtime-interface);
    /// throws `.duplicate` if one with the same `descriptor.id` is registered.
    func register(_ node: any RenderNode) throws(RegistrationError)
    /// Removes `node`, by identity, if this module registered it, e.g. to replace the nodes of a user's list; media
    /// already playing recompiles without it.
    func unregister(_ node: any RenderNode) throws(RegistrationError)
    /// Node types users add to `render.frame-nodes` or `render.display-nodes`, by `graph`; throws `.duplicate` if one with the same `id` is registered, and
    /// stops on invalid parameters (`NodeType.parameterProblem`).
    func register(_ type: any NodeType) throws(RegistrationError)
    /// Removes the node type with `type.id` if this module registered it, e.g. once its file is removed.
    func unregister(_ type: any NodeType) throws(RegistrationError)
}
