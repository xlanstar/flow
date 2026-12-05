import FlowModuleAPI

/// One pass of a user shader at one hook, as MSL with a single kernel and where its resources bind
/// (docs/architecture/modules.md#usershaders). What the compiler caches by source.
struct UserShaderProgram: Sendable, Equatable, Codable {
    /// Where a texture binding of `UserShader.bindings(of:)` goes in the argument table.
    struct Texture: Sendable, Equatable, Codable {
        let texture: Int
        /// For a sampled texture; `nil` for a storage texture, or when the shader samples it with its own sampler, or
        /// not at all.
        let sampler: Int?
    }

    /// A `//!COMPUTE` pass: each threadgroup of `threads` writes a block of output pixels.
    struct Compute: Sendable, Equatable, Codable {
        let blockWidth: Int
        let blockHeight: Int
        let threadsWidth: Int
        let threadsHeight: Int
    }

    let source: String
    let entryPoint: String
    /// The block of `layout`; `nil` if the kernel reads none of it.
    let uniformBuffer: Int?
    /// One per binding, in order; `nil` for a `//!BUFFER` or one the kernel never reads.
    let textures: [Texture?]
    /// One per binding, in order: the buffer index of a `//!BUFFER` the kernel reads, else `nil`.
    let buffers: [Int?]
    let output: Int
    let layout: UserShaderUniformLayout
    /// `nil`: one thread per output pixel.
    let compute: Compute?

    /// The kernel's name in both languages.
    static let entryPoint = "flow_user_pass"
}

/// What a pass's source depends on besides its body: the hook it fires at and the values compiled into it.
struct UserShaderPassContext {
    let shader: UserShader
    let pass: UserShaderPass
    /// The `//!HOOK` name that fired, e.g. `LUMA`.
    let stage: String
    /// Every parameter's value, normalized; `CONSTANT` and `DEFINE` ones are compiled in.
    let parameterValues: [String: Double]

    var bindings: [UserShaderBinding] { shader.bindings(of: pass) }

    var layout: UserShaderUniformLayout {
        UserShaderUniformLayout(
            bindingCount: bindings.count,
            parameters: shader.parameters.filter { $0.mode == .variable || $0.mode == .dynamic }.map(\.name)
        )
    }

    /// Threads per threadgroup of a pass with one thread per output pixel.
    static let fragmentThreads = (width: 16, height: 16)

    var compute: UserShaderProgram.Compute? {
        pass.compute.map {
            UserShaderProgram.Compute(
                blockWidth: $0.blockWidth,
                blockHeight: $0.blockHeight,
                threadsWidth: $0.threadsWidth,
                threadsHeight: $0.threadsHeight
            )
        }
    }

    /// The preamble of mpv names, then `#line` so compiler errors name the file's lines.
    var preamble: String {
        UserShaderGLSL.preamble(for: pass, stage: stage, in: shader, parameterValues: parameterValues)
    }
}
