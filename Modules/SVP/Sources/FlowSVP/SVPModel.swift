import FlowDiagnostics
import FlowModuleAPI
import FlowPlayerAPI
import Observation
import os

let svpLog = FlowLog.logger(module: "FlowSVP")

/// The module while active with SVP installed: while FlowVapourSynth offers its node type, which it registers with
/// `VSRuntime`, SVP's node type and SVP Manager's socket (docs/architecture/modules.md#svp).
@MainActor
@Observable
final class SVPModel {
    /// FlowVapourSynth's node type.
    static let vapourSynthType = "vapoursynth.script"

    /// SVP Manager's socket; `nil` while VapourSynth's node type is not offered.
    private(set) var socket: SVPSocket?

    @ObservationIgnored private let components: any ComponentRegistry
    @ObservationIgnored private let player: any PlayerAPI
    @ObservationIgnored private let setup: SVPSetup
    @ObservationIgnored private var ipc: MPVIPC?
    @ObservationIgnored private var nodeTypesObservation: ObserverToken?

    init(components: any ComponentRegistry, player: any PlayerAPI, setup: SVPSetup) {
        self.components = components
        self.player = player
        self.setup = setup
    }

    func start() {
        nodeTypesObservation = player.observe(.renderNodeTypes) { [weak self] _ in self?.nodeTypesChanged() }
        nodeTypesChanged()
    }

    /// Closes the socket; the host revokes the node type.
    func stop() {
        nodeTypesObservation = nil
        ipc?.stop()
        ipc = nil
        socket = nil
    }

    /// Reads the list now rather than the observed value: registering and revoking publish it again, from within.
    private func nodeTypesChanged() {
        let isOffered = player.value(of: .renderNodeTypes).contains { $0.id == Self.vapourSynthType }
        if isOffered, ipc == nil {
            open()
        } else if !isOffered, let ipc {
            close(ipc)
        }
    }

    private func open() {
        let ipc = MPVIPC(player: player, scripts: setup.scripts)
        // Before registering, which calls `nodeTypesChanged` again.
        self.ipc = ipc
        do {
            try components.register(SVPScriptType(scripts: setup.scripts))
        } catch {
            self.ipc = nil
            svpLog.failure(.info, "SVP not registered", error)
            return
        }
        socket = .opening
        ipc.start(paths: setup.socketPaths) { [weak self, weak ipc] path in
            guard let self, let ipc, self.ipc === ipc else { return }
            socket = path.map(SVPSocket.open) ?? .taken
        }
    }

    /// Removes SVP's entry from `render.frame-nodes` and its node type.
    private func close(_ ipc: MPVIPC) {
        self.ipc = nil
        socket = nil
        ipc.stop()
        do {
            try components.unregister(SVPScriptType(scripts: setup.scripts))
        } catch {
            svpLog.failure(.info, "SVP not unregistered", error)
        }
    }
}
