import FlowModuleAPI

/// mpv's texture names as Flow's hooks and texture namespace (docs/architecture/modules.md#usershaders).
enum UserShaderStage {
    /// The hook a `//!HOOK` name fires at; `nil` for one Flow has no hook for.
    static func hook(_ name: String) -> Hook? {
        switch name {
        case "LUMA": .plane(.luma)
        case "CHROMA": .plane(.chroma)
        case "ALPHA": .plane(.alpha)
        case "RGB": .plane(.rgb)
        case "XYZ": .plane(.xyz)
        case "CHROMA_SCALED": .planeScaled(.chroma)
        case "ALPHA_SCALED": .planeScaled(.alpha)
        case "NATIVE": .native
        // Subtitles blend at `overlay`, so MAIN is before them too.
        case "MAIN", "MAINPRESUB": .main
        case "LINEAR": .linear
        case "SIGMOID": .sigmoid
        case "PREKERNEL": .preKernel
        case "POSTKERNEL": .postKernel
        case "SCALED": .scaled
        case "OUTPUT": .output
        default: nil
        }
    }

    /// The namespace's name for an mpv texture name: libplacebo's MAINPRESUB is MAIN, and NATIVE_CROPPED is NATIVE
    /// while Flow does not crop.
    static func texture(_ name: String) -> DisplayTextureName {
        switch name {
        case "MAINPRESUB": DisplayTextureName("MAIN")
        case "NATIVE_CROPPED": DisplayTextureName("NATIVE")
        default: DisplayTextureName(name)
        }
    }

    /// Whether `name` is the texture a pass hooked at `stage` reads, so it binds its input rather than the namespace.
    static func isHooked(_ name: String, stage: String) -> Bool {
        name == "HOOKED" || texture(name) == texture(stage)
    }
}
