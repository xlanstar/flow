/// A parsed user shader: mpv／libplacebo `//!` blocks in GLSL, or the same blocks in MSL after `//!FLOW <major>`.
public struct UserShader: Sendable, Equatable {
    public var language: UserShaderLanguage
    /// `//!FLOW <major>` of a `.metal` shader, the Shader ABI it was written against; `nil` for `.glsl`.
    public var flowMajorVersion: Int?
    /// In file order, the order they run in.
    public var passes: [UserShaderPass]
    public var textures: [UserShaderTexture]
    public var buffers: [UserShaderBuffer]
    public var parameters: [UserShaderParameter]

    public init(
        language: UserShaderLanguage,
        flowMajorVersion: Int? = nil,
        passes: [UserShaderPass] = [],
        textures: [UserShaderTexture] = [],
        buffers: [UserShaderBuffer] = [],
        parameters: [UserShaderParameter] = []
    ) {
        self.language = language
        self.flowMajorVersion = flowMajorVersion
        self.passes = passes
        self.textures = textures
        self.buffers = buffers
        self.parameters = parameters
    }

    /// Parses a shader file's text; errors carry the 1-based line.
    public init(parsing source: String, language: UserShaderLanguage) throws(UserShaderParseError) {
        var parser = UserShaderParser(source)
        self = try parser.parse(language: language)
    }
}

public enum UserShaderLanguage: String, Sendable, CaseIterable {
    /// mpv／libplacebo GLSL.
    case glsl
    /// MSL against the Flow Shader ABI.
    case metal

    /// The language of a file with this extension, e.g. `glsl`.
    public init?(fileExtension: String) {
        self.init(rawValue: fileExtension.lowercased())
    }
}

/// What a `//!BIND` name refers to.
public enum UserShaderBinding: Sendable, Equatable {
    /// `HOOKED`: the texture the pass runs on.
    case hooked
    /// A hook or `//!SAVE` texture from the texture namespace; mpv skips the pass when it does not exist.
    case texture(String)
    /// A `//!TEXTURE` of the same shader.
    case userTexture(String)
    /// A `//!BUFFER` of the same shader.
    case buffer(String)
}

extension UserShader {
    /// `pass.bindings` resolved in mpv's order: `HOOKED`, then this shader's textures and buffers, then the namespace.
    public func bindings(of pass: UserShaderPass) -> [UserShaderBinding] {
        pass.bindings.map { name in
            if name == "HOOKED" { return .hooked }
            if textures.contains(where: { $0.name == name }) { return .userTexture(name) }
            if buffers.contains(where: { $0.name == name }) { return .buffer(name) }
            return .texture(name)
        }
    }
}

/// A hook block: the pass runs once on each texture in `hooks`.
public struct UserShaderPass: Sendable, Equatable {
    /// Where a pass's output sits relative to its hooked texture (`//!OFFSET`).
    public enum Offset: Sendable, Equatable {
        /// The picture moved by this many output pixels.
        case fixed(x: Double, y: Double)
        /// `ALIGN`: aligned with the source again, undoing earlier offsets, which `HOOKED_pos` then includes.
        case align
    }

    /// `//!COMPUTE <bw> <bh> [<tw> <th>]`: each work group writes a `block` of output pixels with `threads` threads.
    public struct ComputeSize: Sendable, Equatable {
        public var blockWidth: Int
        public var blockHeight: Int
        public var threadsWidth: Int
        public var threadsHeight: Int

        public init(blockWidth: Int, blockHeight: Int, threadsWidth: Int, threadsHeight: Int) {
            self.blockWidth = blockWidth
            self.blockHeight = blockHeight
            self.threadsWidth = threadsWidth
            self.threadsHeight = threadsHeight
        }
    }

    /// `//!HOOK` texture names (mpv stages such as `LUMA` or `MAIN`); a pass without any never runs.
    public var hooks: [String] = []
    /// `//!BIND` names in order: `HOOKED`, a hook or `//!SAVE` texture, a `//!TEXTURE`, or a `//!BUFFER`.
    public var bindings: [String] = []
    /// `//!SAVE`; `nil` replaces the hooked texture.
    public var savedTexture: String?
    /// `//!DESC`.
    public var title: String?
    /// `//!WIDTH`; `HOOKED.w` by default.
    public var width = UserShaderExpression(terms: [.reference(.width("HOOKED"))])
    /// `//!HEIGHT`; `HOOKED.h` by default.
    public var height = UserShaderExpression(terms: [.reference(.height("HOOKED"))])
    /// `//!WHEN`: the pass runs only when this is not 0; always by default.
    public var condition = UserShaderExpression(terms: [.constant(1)])
    public var offset = Offset.fixed(x: 0, y: 0)
    /// `//!COMPONENTS`; `nil` keeps the hooked texture's.
    public var components: Int?
    /// `//!COMPUTE`; `nil` for a fragment-style pass whose `hook()` returns one pixel.
    public var compute: ComputeSize?
    /// Source after the headers, up to the next block.
    public var body = ""
    /// 1-based line of `body`'s first line in the file, to map compiler errors back.
    public var bodyLine = 1

    public init() {}
}

/// A `//!TEXTURE` block: a constant or storage texture passes can `//!BIND`.
public struct UserShaderTexture: Sendable, Equatable {
    public enum Filter: String, Sendable, Equatable {
        case nearest = "NEAREST"
        case linear = "LINEAR"
    }

    public enum Border: String, Sendable, Equatable {
        case clamp = "CLAMP"
        case `repeat` = "REPEAT"
        case mirror = "MIRROR"
    }

    public var name: String
    /// Width, height, depth: 1 to 3 entries.
    public var size: [Int]
    public var format: UserShaderTextureFormat
    public var filter: Filter
    public var border: Border
    /// `//!STORAGE`: passes can write it; may have no data.
    public var isStorage: Bool
    /// Texels row by row, `size` × `format.bytesPerTexel` bytes; empty only for a storage texture.
    public var data: [UInt8]

    public init(
        name: String,
        size: [Int],
        format: UserShaderTextureFormat,
        filter: Filter = .nearest,
        border: Border = .clamp,
        isStorage: Bool = false,
        data: [UInt8] = []
    ) {
        self.name = name
        self.size = size
        self.format = format
        self.filter = filter
        self.border = border
        self.isStorage = isStorage
        self.data = data
    }
}

/// A libplacebo texture format name such as `rgba16hf`: components, bits per component, and a suffix for the type.
public struct UserShaderTextureFormat: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case unorm
        case snorm
        case uint
        case sint
        case float
    }

    public var components: Int
    /// Of the texture the shader samples.
    public var bitsPerComponent: Int
    public var kind: Kind
    /// Of the data in the file: 32 for libplacebo's `16f`, half-float textures it fills from 32-bit floats.
    public var dataBitsPerComponent: Int

    public var bytesPerTexel: Int { components * dataBitsPerComponent / 8 }
    /// Integer textures cannot be sampled with `LINEAR`.
    public var isFilterable: Bool { kind != .uint && kind != .sint }

    public init(components: Int, bitsPerComponent: Int, kind: Kind, dataBitsPerComponent: Int? = nil) {
        self.components = components
        self.bitsPerComponent = bitsPerComponent
        self.kind = kind
        self.dataBitsPerComponent = dataBitsPerComponent ?? bitsPerComponent
    }

    /// `r`, `rg`, `rgb`, or `rgba`, then 8, 16, or 32, then nothing (unorm), `s` (snorm), `u` (uint), `i` (sint),
    /// `hf` (16-bit float), or `f` (32-bit float; for 16, half floats filled from 32-bit ones, as libplacebo's).
    public init?(name: String) {
        let channels = name.prefix { "rgba".contains($0) }
        let bits = name.dropFirst(channels.count).prefix(while: \.isNumber)
        let suffix = name.dropFirst(channels.count + bits.count)
        guard let components = ["r", "rg", "rgb", "rgba"].firstIndex(of: String(channels)).map({ $0 + 1 }),
              let bitsPerComponent = Int(bits)
        else { return nil }
        let kind: Kind
        switch (suffix, bitsPerComponent) {
        case ("", 8), ("", 16): kind = .unorm
        case ("s", 8), ("s", 16): kind = .snorm
        case ("u", 8), ("u", 16), ("u", 32): kind = .uint
        case ("i", 8), ("i", 16), ("i", 32): kind = .sint
        case ("hf", 16), ("f", 16), ("f", 32): kind = .float
        default: return nil
        }
        self.init(components: components, bitsPerComponent: bitsPerComponent, kind: kind, dataBitsPerComponent: suffix == "f" ? 32 : nil)
    }
}

/// A `//!BUFFER` block: a uniform or storage block passes can `//!BIND`; its variables are in scope by name.
public struct UserShaderBuffer: Sendable, Equatable {
    /// `//!VAR <type> <name>[<count>]`.
    public struct Variable: Sendable, Equatable {
        public var type: UserShaderVariableType
        public var name: String
        /// `nil` for a single value.
        public var arrayCount: Int?

        public init(type: UserShaderVariableType, name: String, arrayCount: Int? = nil) {
            self.type = type
            self.name = name
            self.arrayCount = arrayCount
        }
    }

    public var name: String
    /// `//!STORAGE`: a read-write storage block; otherwise a uniform block.
    public var isStorage: Bool
    public var variables: [Variable]
    /// Initial contents in the runtime's block layout (std140 or std430); empty for zeros.
    public var data: [UInt8]

    public init(name: String, isStorage: Bool = false, variables: [Variable] = [], data: [UInt8] = []) {
        self.name = name
        self.isStorage = isStorage
        self.variables = variables
        self.data = data
    }
}

/// A GLSL numeric type: scalar, vector (`rows` > 1), or float matrix (`columns` > 1).
public struct UserShaderVariableType: Sendable, Equatable {
    public enum Scalar: String, Sendable, Equatable {
        case float
        case int
        case uint
    }

    public var scalar: Scalar
    public var columns: Int
    public var rows: Int

    public init(scalar: Scalar, columns: Int = 1, rows: Int = 1) {
        self.scalar = scalar
        self.columns = columns
        self.rows = rows
    }

    /// `float`, `vec2`…`vec4`, `int`, `ivec2`…, `uint`, `uvec2`…, `mat2`…`mat4`, `mat2x3`…`mat4x3`.
    public init?(glslName: String) {
        guard let type = Self.all.first(where: { $0.glslName == glslName }) else { return nil }
        self = type
    }

    /// Every type `init(glslName:)` accepts.
    static let all: [Self] = [Scalar.float, .int, .uint].flatMap { scalar in (1...4).map { Self(scalar: scalar, rows: $0) } }
        + (2...4).flatMap { columns in (2...4).map { Self(scalar: .float, columns: columns, rows: $0) } }

    public var glslName: String {
        if columns > 1 { return columns == rows ? "mat\(columns)" : "mat\(columns)x\(rows)" }
        guard rows > 1 else { return scalar.rawValue }
        let prefix = switch scalar {
        case .float: "vec"
        case .int: "ivec"
        case .uint: "uvec"
        }
        return "\(prefix)\(rows)"
    }
}

/// A `//!PARAM` block: a value each `render.display-nodes` entry of the shader sets, in scope by name in passes and
/// expressions.
public struct UserShaderParameter: Sendable, Equatable {
    /// `//!TYPE`'s scalar type.
    public enum ValueType: String, Sendable, Equatable {
        case float
        case int
        case uint
    }

    /// How the value reaches the shader (`//!TYPE` qualifier).
    public enum Mode: Sendable, Equatable {
        /// A uniform, updated when the value changes.
        case variable
        /// `DYNAMIC`: a uniform expected to change often.
        case dynamic
        /// `CONSTANT`: a compile-time constant; a change recompiles.
        case constant
        /// `DEFINE`: an integer `#define`, usable in `#if`; a change recompiles.
        case define
    }

    public var name: String
    /// `//!DESC`.
    public var title: String?
    public var type: ValueType
    public var mode: Mode
    /// `//!MINIMUM`, or the type's lowest finite value (a `float` has no infinities); 0 for `ENUM`.
    public var minimum: Double
    /// `//!MAXIMUM`, or the type's highest finite value; the last choice's index for `ENUM`.
    public var maximum: Double
    /// The block's body; the first choice (0) for `ENUM`.
    public var defaultValue: Double
    /// `//!TYPE ENUM` names, each defined as its index; empty otherwise.
    public var choices: [String]

    public init(
        name: String,
        title: String? = nil,
        type: ValueType,
        mode: Mode = .variable,
        minimum: Double,
        maximum: Double,
        defaultValue: Double,
        choices: [String] = []
    ) {
        self.name = name
        self.title = title
        self.type = type
        self.mode = mode
        self.minimum = minimum
        self.maximum = maximum
        self.defaultValue = defaultValue
        self.choices = choices
    }
}
