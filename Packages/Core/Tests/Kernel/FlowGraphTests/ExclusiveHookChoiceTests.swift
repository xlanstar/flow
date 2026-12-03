@testable import FlowGraph
import FlowModuleAPI
import Testing

/// `render.scale`, `render.tonemap`, and `render.dither` at the exclusive hooks (docs/architecture/rendering.md#hook-points).
struct ExclusiveHookChoiceTests {
    @Test("Each property value lets every node, none, or the named one take the hook", arguments: [
        (HookChoice(ScalerChoice("auto")), NodeCandidates.all),
        (HookChoice(ScalerChoice("bilinear")), .none),
        (HookChoice(ScalerChoice("lanczos")), .only("lanczos")),
        (HookChoice(ToneMapChoice("auto")), .all),
        (HookChoice(ToneMapChoice("system")), .none),
        (HookChoice(ToneMapChoice("bt2390")), .none),
        (HookChoice(ToneMapChoice("hable")), .only("hable")),
        (HookChoice(DitherChoice("auto")), .all),
        (HookChoice(DitherChoice("no")), .none),
        (HookChoice(DitherChoice("ordered")), .none),
        (HookChoice(DitherChoice("fruit")), .only("fruit")),
    ])
    func candidates(choice: HookChoice, candidates: NodeCandidates) {
        #expect(choice.candidates == candidates)
    }

    @Test("Candidates contain every id, none, or only the named one")
    func candidatesContain() {
        #expect(NodeCandidates.all.contains("lanczos"))
        #expect(!NodeCandidates.none.contains("lanczos"))
        #expect(NodeCandidates.only("lanczos").contains("lanczos"))
        #expect(!NodeCandidates.only("lanczos").contains("ewa-lanczos"))
    }

    @Test("RenderOptions has a choice at each exclusive hook, from its property")
    func choiceAtEachExclusiveHook() {
        let options = RenderOptions(scaler: .node("lanczos"), toneMapper: .node("hable"), dither: .node("fruit"))
        let hooks = Hook.allCases.filter { options.choice(at: $0) != nil }
        #expect(hooks == Hook.allCases.filter(\.isExclusive))
        #expect(hooks.compactMap { options.choice(at: $0)?.property } == ["render.scale", "render.tonemap", "render.dither"])
        #expect(hooks.compactMap { options.choice(at: $0)?.candidates } == [.only("lanczos"), .only("hable"), .only("fruit")])
    }
}
