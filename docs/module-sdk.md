# Module development

> Write third-party modules for Flow in Swift, Rust, C, or C++: new sources, containers, decoders, and image processing.

A module is a dylib that Flow loads at startup. It registers components with Flow, such as a media source for `smb://`, a decoder, or a Display Graph node that upscales the picture. Swift modules use the SDK `FlowModuleSDK`, Rust modules the crate `flow-module-sdk`; C and C++ use the C ABI in `flow_module.h` directly. The command line tool `flow-module` creates projects, builds, checks, and packs them into a `.flowmodule`.

**Warning**: ABI 0 is a preview. Any release may change it (see [Versions](#versions)).

## Quick start

You need Apple Silicon, macOS 26 or later, and Swift 6.2 or later (Xcode or the Command Line Tools). Rust modules need Rust 1.85 or later; C++ modules need CMake 3.24 or later. Shaders of [Display Graph nodes](#display-graph-nodes) also need Xcode and its Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`).

```sh
brew install xlanstar/tap/flow-module   # see installation.md#flow-module
flow-module init --id com.example.hello hello
cd hello
swift test           # unit tests, with a fake Flow
flow-module build    # builds and packs .build/flow-module/com.example.hello-0.1.0.flowmodule
flow-module test     # checks it through Flow's loader
flow-module run      # opens it in a new Flow
```

`init` prints the next steps for the language you choose:

| Language | `init` | Unit tests | Project |
| --- | --- | --- | --- |
| Swift | `flow-module init --id <id> <dir>` | `swift test` | SwiftPM, with `FlowModuleSDK` from [`flow-module-sdk`](https://github.com/xlanstar/flow-module-sdk) |
| Rust | `--lang rust` | `cargo test` | Cargo, with the crate `flow-module-sdk` |
| C | `--lang c` | `swift test` | A SwiftPM C target; its tests are Swift, with `FlowModuleSDKTesting` |
| C++ | `--lang cpp` | `flow-module build`, then `ctest --test-dir .build/cmake` | CMake, which fetches the SDK's `FlowModule::ABI` with FetchContent |

`build`, `test`, and `run` are the same for all four.

- `--id` is reverse DNS and cannot start with `dev.lanstar.flow.`. `--name` is the name Flow shows; by default, the words of the directory's name, capitalized.
- The project is named after the directory: `hello` gives the module type `HelloModule` and the Rust crate `hello`. Without a directory, `init` uses the current one. It never overwrites a file.
- `--sdk <Flow checkout>` uses the SDK in a checkout instead of the released one (see the [FAQ](#faq)).

## Concepts

- **Module**: a dylib and its [manifest](#manifest), packed as a [`.flowmodule`](#flowmodule). The dylib exports the entry point `flow_module_v0` (0 is the ABI version), which Flow calls once, on the main thread.
- **Component**: a media source, demuxer, video, audio, or subtitle decoder, or Display Graph node that the module registers in `activate`. Where several can do the job, Flow tries them in preference order, and goes on to the next when `make` or `open` fails. External modules come after the built-in ones by default (see `placement` in the manifest).
- **Property**: a module can register Properties of its own (capability `vocabulary.property`), such as a node's strength or a switch. Names follow the rules of component ids. `settings.json` can hold one (if `savable`), and MCP and `input.conf` can set it; Flow removes it when the module is deactivated. Types are bool, int, double (int and double with an optional range that values are clamped to), string, and choice. In Swift, `components.register(PropertyDescriptor(name:kind:savable:summary:))`; in Rust, `components.register_property(PropertyDescriptor { .. })`; in C, JSON for `register_property` (see `flow_module.h`).
- **Node type**: a kind of node users add to the list `render.display-nodes` or `render.frame-nodes`, each entry with its own parameters, such as a shader with its settings. See [Node types](#node-types).
- **Capability and `uses`**: each kind of component belongs to a capability, such as `media.source` or `video.decoder`. Registering one that Flow or the module's `uses` lacks fails, with a message that says which side lacks it. Swift's `uses` and Rust's `USES` default to everything the SDK supports; override them only to leave some out or to add an `x-` capability. C and C++ list theirs in `FlowModule.uses`.
- **Component id**: the module's id (`id` in the manifest), a `.`, and a name, such as `com.example.hello.source`; registering any other fails. Use `host.componentID("source")` in Swift and `host.component_id("source")` in Rust; in C, `FlowHost.module_id` and the name.
- **Threads**: Flow calls a component's methods on background threads, where they may block. Only `cancel` can come from any thread; it makes a blocked call return soon. Nodes have [rules of their own](#rules). The SDK's doc comments and `flow_module.h` give the details of each method.
- **Lifecycle**: Flow calls `activate` each time the module is enabled and `deactivate` when it is disabled, and revokes its registrations itself. When the module is uninstalled or updated, Flow releases every component, then calls the module's `destroy`. The dylib is never unloaded.
- **Errors and logs**: errors read `message (code)`, the code being the lowercase name of a `FLOW_ERROR_*`, such as `Flow lacks media.demuxer (incompatible)`. To see what the module logs, run `log stream --level info --predicate 'subsystem == "Flow" && category == "com.example.hello"'`.
- **Files**: `storageDirectory()` is the module's own directory, available from the first `activate` on. `resourcesDirectory()` is `Contents/Resources/` of the `.flowmodule`, for example for a metallib. In C they are `FlowHost.storage_directory` and `resources_directory`.

## Write a module

This module lets Flow open `hello://` URLs, whose content is the five bytes `hello`.

### Swift

```swift
import FlowModuleSDK
import Foundation

// The entry point Flow looks for; the 0 in its name is the ABI version.
@_cdecl("flow_module_v0")
public func flowModuleV0(host: UnsafeRawPointer?, module: UnsafeMutableRawPointer?, error: UnsafeMutableRawPointer?) -> Int32 {
    FlowModuleSDK.entry(HelloModule.self, host: host, module: module, error: error)
}

final class HelloModule: FlowModule {
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func activate(_ components: ComponentRegistry) throws {
        try components.register(HelloSourceFactory(id: host.componentID("source")))
    }
}

struct HelloSourceFactory: MediaSourceFactory {
    let id: String
    let schemes: Set<String> = ["hello"]

    func open(_ url: URL) throws -> HelloSource {
        HelloSource(url: url)
    }
}

struct HelloSource: MediaSource {
    let url: URL
    let bytes = Array("hello".utf8)

    var isSeekable: Bool { true }
    var length: Int64? { Int64(bytes.count) }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard offset >= 0, offset < bytes.count else { return 0 }
        let count = min(buffer.count, bytes.count - Int(offset))
        buffer.copyBytes(from: bytes[Int(offset)..<Int(offset) + count])
        return count
    }
}
```

| Capability | Register | Who calls it, and where |
| --- | --- | --- |
| `.mediaSource` | `MediaSourceFactory` -> `MediaSource` | Chosen by URL scheme; `open` and `read` may block on I/O |
| `.mediaDemuxer` | `DemuxerFactory` -> `Demuxer` | The highest `probe` score wins; every later call comes from one background thread |
| `.videoDecoder` | `VideoDecoderFactory` -> `VideoDecoder` | Chosen by `support`; frames are IOSurface-backed `CVPixelBuffer`s pushed to a `FrameSink` |
| `.audioDecoder` | `AudioDecoderFactory` -> `AudioDecoder` | Chosen by `support`; writes PCM to a `PCMSink` |
| `.subtitleDecoder` | `SubtitleDecoderFactory` -> `SubtitleDecoder` | Chosen by `support`; adds events to a `SubtitleEventSink` |
| `.displayNode`, `.displayNodeMetal4` | `Metal4ShaderNode` | See [Display Graph nodes](#display-graph-nodes) |
| `.displayNode`, `.displaySamplerMetal4` | `Metal4SamplerNode` | See [Samplers](#samplers) |
| `.nodeType` (and for the Frame Graph `.frameNode`, `.frameNodeMetal4`, and to read neighboring frames `.frameNodeWindow`) | `NodeType` | See [Node types](#node-types) |

- The `Package.swift` that `init` writes renames the SDK with `moduleAliases: ["FlowModuleSDK": "FlowModuleSDK_<id>"]`, the id's `.` written as `_` and `-` as `__`. Every Swift module carries a copy of the SDK; under one name, Flow would load ObjC classes of the same name from each module and activate them more slowly. Sources still `import FlowModuleSDK`. Add the alias yourself to a project `init` did not create; it need not follow a later change of the id.
- The entry point makes the module with `init(host:)` on the main thread. To refuse to load, for example when `host.capabilities` lacks one the module needs, throw `ModuleError(.incompatible, ...)`.
- Throw a `ModuleError` to choose the code, such as `.resetRequired`; any other error becomes `.failed` with its description. `host.log(.info, "...")` writes to Flow's log.
- Do not use `Bundle.module` in the module: it does not resolve inside Flow. Use `host.resourcesDirectory()`.
- **Packet memory**: a decoder's `packet.bytes` are valid only during `decode`. To use them later, `retain()` `packet.owner`, then `release()` it. A demuxer whose packets point into its own buffer passes `host.makeReference(to:)` of the object that holds the buffer as `owner`; Flow releases it when done.

### Rust

The traits of `flow-module-sdk` match the Swift protocols, with Rust naming (`MediaSourceFactory`, `register_media_source`, `PcmFormat`). Run `cargo doc --features flow-module-sdk/testing` in the project and open `target/doc/flow_module_sdk/index.html` for the API documentation.

```rust
use flow_module_sdk::*;

// Exports flow_module_v0, the entry point Flow looks for.
flow_module!(HelloModule);

pub struct HelloModule {
    host: ModuleHost,
}

impl FlowModule for HelloModule {
    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        Ok(Self { host })
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        components.register_media_source(HelloSourceFactory { id: self.host.component_id("source") })
    }
}

struct HelloSourceFactory {
    id: String,
}

impl MediaSourceFactory for HelloSourceFactory {
    type Product = HelloSource;

    fn id(&self) -> &str {
        &self.id
    }

    fn schemes(&self) -> &[&str] {
        &["hello"]
    }

    fn open(&self, _url: &str) -> Result<HelloSource, ModuleError> {
        Ok(HelloSource)
    }
}

struct HelloSource;

impl MediaSource for HelloSource {
    fn is_seekable(&self) -> bool {
        true
    }

    fn length(&self) -> Option<i64> {
        Some(5)
    }

    fn read(&self, buffer: &mut [u8], offset: i64) -> Result<usize, ModuleError> {
        let rest = usize::try_from(offset).ok().and_then(|offset| b"hello".get(offset..)).unwrap_or_default();
        let count = rest.len().min(buffer.len());
        buffer[..count].copy_from_slice(&rest[..count]);
        Ok(count)
    }
}
```

- **Errors**: return a `ModuleError`, for example with `ErrorCode::RESET_REQUIRED`. `?` turns any other `std::error::Error`, including Metal's `NSError`, into `ErrorCode::FAILED`. `ModuleError` itself is not a `std::error::Error`; in a function that returns `Box<dyn Error>`, convert it with `.map_err(|error| error.to_string())`.
- **Panics**: a panic in a callback does not cross the boundary; the call fails with `ErrorCode::FAILED`. Do not set `panic = "abort"`, which would end Flow.
- **Threads**: factories, media sources, and nodes are `Send + Sync`. The objects factories make are `Send`, and their methods are called one at a time. A demuxer that must stop a blocked read from another thread implements `canceller`.
- **Flow's objects**: a `HostMediaSource`, `MediaOpener`, or `FrameSink` from Flow is valid until its demuxer or decoder is dropped; afterwards `read` and `open` fail with `ErrorCode::REVOKED` and the rest do nothing. A source that a `MediaOpener` opened is valid until you drop it. `PcmSink` is lent only to `decode` and `drain`.
- **Packets**: a demuxer makes packets with `host.share_bytes(data)` and `Packet::new`; Flow drops `data` when done. A decoder calls `packet.retain_bytes()` to use the bytes after `decode`. `share_bytes` and `make_reference` panic outside a call from Flow; on a thread of your own, use the `unsafe` `share_bytes_unchecked` and `make_reference_unchecked` while Flow still holds an object of the module.
- **Pictures**: `PixelBuffer` holds a `CVPixelBuffer` by CF's rules (`from_create_rule`, `from_get_rule`).

### C

The comment at the top of `flow_module.h` holds the rules:

- Each struct starts with `size`; set it to its `sizeof`.
- Functions Flow calls are in vtables and get `ctx` back unchanged. An optional function you do not implement is `NULL`.
- Write a struct's typedef name (`FlowHost`), not `struct FlowHost`: the tag carries a layout revision, such as `FlowHost_r1`, which Swift diagnostics and debuggers also show.

C++ is written the same way. Exceptions must not cross the boundary: catch them in every function Flow calls.

```c
#include <flow_module.h>
#include <string.h>

static const FlowStr uses[] = {FLOW_STR(FLOW_CAP_MEDIA_SOURCE)};
static const char hello[] = "hello";

static FlowStr source_url(void *ctx) {
    (void)ctx;
    return FLOW_STR("hello://");
}

static uint8_t source_is_seekable(void *ctx) {
    (void)ctx;
    return 1;
}

static int64_t source_length(void *ctx) {
    (void)ctx;
    return sizeof hello - 1;
}

static int64_t source_read(void *ctx, void *buffer, uint64_t count, int64_t offset, FlowError *error) {
    (void)ctx, (void)error;
    if (offset < 0 || offset >= (int64_t)sizeof hello - 1) return 0;
    uint64_t rest = sizeof hello - 1 - (uint64_t)offset;
    uint64_t length = count < rest ? count : rest;
    memcpy(buffer, hello + offset, length);
    return (int64_t)length;
}

static int32_t open_hello(void *ctx, FlowStr url, FlowMediaSource *source, FlowError *error) {
    (void)ctx, (void)url, (void)error;
    *source = (FlowMediaSource){.size = sizeof *source, .url = source_url, .is_seekable = source_is_seekable,
                                .length = source_length, .read = source_read};
    return FLOW_OK;
}

static int32_t activate(void *ctx, const FlowComponentRegistry *registry, FlowError *error) {
    (void)ctx;
    static const FlowStr schemes[] = {FLOW_STR("hello")};
    FlowComponentInfo info = {.size = sizeof info, .id = FLOW_STR("com.example.hello.source"), .schemes = schemes,
                              .scheme_count = 1};
    FlowMediaSourceFactory factory = {.size = sizeof factory, .open = open_hello};
    return registry->register_media_source(registry->ctx, &info, &factory, error);
}

// The entry point Flow looks for; the 0 in its name is the ABI version.
int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *error) {
    (void)host, (void)error;
    module->uses = uses;
    module->use_count = sizeof uses / sizeof uses[0];
    module->activate = activate;
    return FLOW_OK;
}
```

- `FLOW_STR("...")` is the `FlowStr` of a string literal, as an initializer or an argument.
- Flow copies `info` and the factory at registration. It calls the factory's optional `destroy` once it no longer uses it.
- To fail, describe the reason with `host->error_set(host->ctx, error, FLOW_STR("..."))` and return a `FLOW_ERROR_*`.

## Display Graph nodes

A node processes each frame on Flow's Metal 4 runtime, for example to upscale or sharpen it. The examples below invert the picture with this shader:

```cpp
#include <metal_stdlib>
#include "Flow/ShaderABI.h"

using namespace metal;

[[kernel]] void invert(texture2d<float> input [[texture(0)]], texture2d<float, access::write> output [[texture(1)]],
                       uint2 pixel [[thread_position_in_grid]]) {
    if (any(pixel >= uint2(output.get_width(), output.get_height()))) return;
    const float4 color = input.read(pixel);
    output.write(float4(1.0f - color.rgb, color.a), pixel);
}
```

Where shaders go and what their metallib is called depends on the build system. In every case `flow-module build` puts the metallib into `Contents/Resources/` of the `.flowmodule`, and the include path has the SDK's Shader ABI headers (`#include "Flow/ShaderABI.h"`) and `Shaders/Include/`.

| Build system | Shaders | Metallib |
| --- | --- | --- |
| SwiftPM (Swift, C) | `Shaders/*.metal` of the target, such as `Sources/Hello/Shaders/Invert.metal`, compiled by the SDK's plugin `FlowMetalLibrary`. The templates include it; the target needs `exclude: ["Shaders"]` | `<target>.metallib` |
| Cargo | `Shaders/*.metal` at the project's root | `<library>.metallib`, after the crate's lib name, such as `hello` |
| CMake | `Shaders/*.metal` at the project's root | `<target>.metallib` |

`host.makeShaderLibrary(device:)` in Swift and `host.make_shader_library(device, None)` in Rust load the only metallib; pass a name if there are several. C and C++ append the file name to `FlowHost.resources_directory`.

### Rules

**Three calls**

| Call | Thread | What it does |
| --- | --- | --- |
| `configure` | Main, each time the graph compiles | Returns the output's spec. Failing leaves the node out |
| `prepare` | Any but Render, possibly several at once | Makes the pipeline state for a device, once per device. Must not depend on `configure`: `flow-module test` also prepares nodes left out |
| `encode` | Render, each frame | Binds and dispatches. **Must not block or allocate**, and must write all of `pass.output` |

**Position.** `hook` is one of mpv's hooks (see [Hook points](architecture/rendering.md#hook-points)), and `pass.input` is the picture there. Nodes at one hook run in registration order; those of [node type](#node-types) entries follow, in the list's order. If the order depends on a mode, register one node per position, let `configure` decide what that position does, and fail where it does nothing.

**Output**

- The `output` that `configure` returns sets the size and format of `pass.output`: return twice the size to upscale by 2.
- At `scale`, the size must be `context.scaledSize`. After `scale`, it must be the input's size (the whole output, black bars included, not `scaledSize`) without an offset. An `isPointwise` node keeps its input's size and offset. Otherwise Flow leaves the node out.
- `context.nativeSize` is the size of `NATIVE`: the source's, unless an earlier node changed it at `plane(luma)` or `native`, for example by upscaling luma. Do not bind `NATIVE` just for its size: that costs a pass that merges the planes each frame.
- A `TextureFormat`, also of a scratch texture, is 1, 2, or 4 channels of 16 or 32-bit float. The output needs every channel of the picture, or Flow leaves the node out. On the luma plane use `r16Float` and on chroma `rg16Float`, which take 1/4 and 1/2 of the memory and bandwidth of `rgba16Float`; keeping `input.pixelFormat` does that. Outputs saved with `savedTexture` may have any format, such as one channel for statistics. A channel the format lacks reads as 0, and alpha as 1.

**Leaving a node out.** A node whose `configure` fails is not in this version of the picture, for example because `context.scaledSize` needs no upscaling; the statistics show the reason. Flow calls `configure` again when a size, a Property the node lists, or the video changes.

**Several dispatches.** A node has one pass, which may dispatch several times.

- Declare intermediate textures as `scratch` in what `configure` returns, each with a size and format; `pass.scratch` has them in that order. Flow allocates them with the graph and shares their memory with textures not in use at the same time, so `encode` allocates nothing and the node keeps no state per size.
- Their contents are undefined when the pass starts. Before a dispatch reads what an earlier one wrote, add a barrier. Swift: `encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)`. Rust: `encoder.barrierAfterEncoderStages_beforeEncoderStages_visibilityOptions(MTLStages::Dispatch, MTLStages::Dispatch, MTL4VisibilityOptions::Device)`, with `MTL4CommandEncoder`, `MTLStages`, and `MTL4VisibilityOptions` from `objc2_metal`.
- Each dispatch can use a `Metal4ComputeKernel` of its own, whose `size` is the texture it writes, such as `pass.scratch[0]`.

**Textures across hooks.** `savedTexture` saves the output under a name and leaves the picture at the hook as it was, so the output can have any size. Later nodes, at any hook, bind it through `bindings`: `pass.bindings` has them in that order, `context.bindings` their sizes. This is mpv's `//!SAVE` and `//!BIND`. A name resolves first to what the same module's registered nodes saved, or for a node of a [node type](#node-types), what its own entry saved; then to whatever node saved it last, as `//!BIND` does across files. Names therefore need no prefix. A node at `scale`, `tonemap`, or `dither` replaces that step and cannot save.

**Parameters.** `context.properties` holds the values of the Properties listed in `properties`: Flow's (see [Properties](properties.md)) or the module's own. Flow configures the node again when one changes. Values are as in MCP's JSON, so a whole `double` may read as `.int`; use `value.double` in Swift and `as_f64()` in Rust.

**From `configure` to `encode`.** Put what `configure` decided, such as a mode or a Property's value, into the `state` it returns (Swift: any `Sendable` class; Rust: `Arc<dyn Any + Send + Sync>`), and read it from `pass.state` (Rust: `pass.state::<T>()`). Do not keep it in the node: `configure` can run while `encode` still runs for an older plan. Flow releases a `state` on the main thread once the GPU finished the frames that used it. This needs the capability `display.node.state`, which the SDKs list by default; where Flow lacks it, `pass.state` is empty.

**Resources**

- Return your own buffers and textures to Flow in a residency set.
- Write each frame's constants into the uniforms (`pass.uniformLength` bytes) and bind them at `pass.uniformAddress`: `pass.storeUniform(value, at: offset)` in Swift, `pass.store_uniform(offset, &value)` in Rust. Offsets follow the alignment of the shader's struct. A write out of range or unaligned ends the process in Swift; in Rust it panics, which skips the rest of `encode`.
- `pass.storeFrameInfo(at: 0)` (Rust: `pass.store_frame_info(0)`) writes `FlowFrameInfo` into the uniforms at that offset, a multiple of 16: the source size, frame number, random values, and more. Shaders read it as `flow::FlowFrameInfo` from `Flow/ShaderABI.h`, in the SDK's `Shaders/Include/`.

**Release.** Flow may still call a node after `deactivate`, until it releases it on the main thread once the GPU is done.

### Swift

Implement `Metal4ShaderNode`, and register it in `HelloModule.activate` with `try components.register(InvertNode(host: host))`:

```swift
import FlowModuleSDK
import Metal

final class InvertNode: Metal4ShaderNode {
    let descriptor: NodeDescriptor
    let host: ModuleHost
    // The function, and how many textures and buffers its argument table binds.
    private let kernel = Metal4ComputeKernel(function: "invert", textures: 2)

    init(host: ModuleHost) {
        self.host = host
        descriptor = NodeDescriptor(id: host.componentID("invert"), hook: .main, isPointwise: true)
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws {
        try kernel.prepare(device: device, library: host.makeShaderLibrary(device: device))
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        kernel.dispatch(encoder, size: pass.output) { table in
            table.setTexture(pass.input.texture.gpuResourceID, index: 0)
            table.setTexture(pass.output.gpuResourceID, index: 1)
        }
    }
}
```

- Read `pass.scratch` and `pass.bindings` by `count` and index only; an index out of range ends the process. Array literals such as `[.device]` allocate in debug builds; `encodeAllocations` finds such allocations (see [Testing](#testing)).
- Return a residency set of your own from `residencySet`.

### Rust

Implement `ShaderNode` and `Metal4ShaderNode`, for example in `src/invert.rs`. In `lib.rs`, add `mod invert;`, and in `HelloModule::activate`, `components.register_display_node(invert::InvertNode::new(self.host))?;`:

```rust
use flow_module_sdk::objc2::runtime::ProtocolObject;
use flow_module_sdk::objc2_metal::{MTL4ComputeCommandEncoder, MTLDevice};
use flow_module_sdk::*;

pub struct InvertNode {
    host: ModuleHost,
    // The function, and how many textures and buffers its argument table binds.
    kernel: Metal4ComputeKernel,
}

impl InvertNode {
    pub fn new(host: ModuleHost) -> Self {
        Self { host, kernel: Metal4ComputeKernel::new("invert", 2, 0) }
    }
}

impl ShaderNode for InvertNode {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor { is_pointwise: true, ..NodeDescriptor::new(self.host.component_id("invert"), Hook::Main) }
    }

    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        Ok((*input).into())
    }
}

impl Metal4ShaderNode for InvertNode {
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        self.kernel.prepare(device, || self.host.make_shader_library(device, None))
    }

    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4NodePass<'_>) {
        self.kernel.dispatch(encoder, pass.output, |table| {
            table.set_texture(pass.input.texture, 0);
            table.set_texture(pass.output, 1);
        });
    }
}
```

- `dispatch` runs one thread per pixel of the texture; `dispatch_threads` (Swift: `dispatch(_:width:height:)`) takes the number of threads, for example for part of a texture. `table` binds with `set_texture` and `set_address` (such as `pass.uniform_address`), and panics at an index not below the counts given to `Metal4ComputeKernel::new`. `pass.scratch` is a slice of textures; read `pass.bindings` with `get` and `iter`. To write uniforms, take `mut pass` in `encode`.
- Keep a residency set, buffer, or texture of your own in a `Metal4NodeObject`, such as `Metal4NodeObject<dyn MTLResidencySet>`: make it once in `prepare` with `self.residency.prepare(device, || ...)`, and return `self.residency.get()` from `residency_set`. It is `Send + Sync`, so the node needs no `unsafe`.
- The crate re-exports `objc2`, `objc2_metal`, and `objc2_foundation` with the features a node needs. Depend on `objc2-metal` 0.3.2 or later yourself only for other Metal APIs.

### C and C++

A node calls Metal, so write it in Objective-C (a `.m` file in the SwiftPM C target) or Objective-C++. There, `flow_module.h` declares Metal objects as `id<MTLDevice>` and so on. Register the node with `register_display_node`; its descriptor is JSON, whose keys and defaults are in the header at `FlowDisplayNode`:

```objc
#include <flow_module.h>
#import <Metal/Metal.h>
#include <os/lock.h>
#include <string.h>

static const FlowHost *host;  // saved by the entry point
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static id<MTLComputePipelineState> pipeline;
static id<MTL4ArgumentTable> table;

static int32_t configure(void *ctx, const FlowNodeSpec *input, FlowStr context, FlowNodeTextures *textures,
                         FlowError *error) {
    (void)ctx, (void)context, (void)error;
    textures->output->width = input->width;
    textures->output->height = input->height;
    textures->output->pixel_format = input->pixel_format;
    return FLOW_OK;
}

static int32_t prepare(void *ctx, FlowMTLDevice device, FlowError *error) {
    (void)ctx;
    os_unfair_lock_lock(&lock);
    if (!pipeline) {
        FlowStr resources = {NULL, 0};
        if (host->resources_directory(host->ctx, &resources, error) == FLOW_OK) {
            NSString *path = [[NSString alloc] initWithBytes:resources.data length:resources.length
                                                    encoding:NSUTF8StringEncoding];
            NSURL *url = [NSURL fileURLWithPath:[path stringByAppendingPathComponent:@"Hello.metallib"]];
            id<MTLFunction> function = [[device newLibraryWithURL:url error:nil] newFunctionWithName:@"invert"];
            MTL4ArgumentTableDescriptor *descriptor = [[MTL4ArgumentTableDescriptor alloc] init];
            descriptor.maxTextureBindCount = 2;
            table = [device newArgumentTableWithDescriptor:descriptor error:nil];
            pipeline = function ? [device newComputePipelineStateWithFunction:function error:nil] : nil;
        }
    }
    int32_t result = pipeline && table ? FLOW_OK : FLOW_ERROR_FAILED;
    if (result != FLOW_OK) host->error_set(host->ctx, error, FLOW_STR("cannot make invert"));
    os_unfair_lock_unlock(&lock);
    return result;
}

static void encode(void *ctx, FlowMTL4ComputeCommandEncoder encoder, const FlowMetal4NodePass *pass) {
    (void)ctx;
    [table setTexture:pass->input.gpuResourceID atIndex:0];
    [table setTexture:pass->output.gpuResourceID atIndex:1];
    [encoder setComputePipelineState:pipeline];
    [encoder setArgumentTable:table];
    [encoder dispatchThreads:MTLSizeMake(pass->output.width, pass->output.height, 1)
        threadsPerThreadgroup:MTLSizeMake(pipeline.threadExecutionWidth, 1, 1)];
}

static const FlowMetal4Node metal4 = {.size = sizeof metal4, .prepare = prepare, .encode = encode};

// Called by activate; FlowModule.uses also lists FLOW_CAP_DISPLAY_NODE and FLOW_CAP_DISPLAY_NODE_METAL4.
int32_t register_invert(const FlowComponentRegistry *registry, FlowError *error) {
    FlowComponentInfo info = {.size = sizeof info, .id = FLOW_STR("com.example.hello.invert")};
    FlowDisplayNode node = {.size = sizeof node, .runtime = FLOW_STR(FLOW_RUNTIME_METAL4),
                            .descriptor = FLOW_STR("{\"hook\": \"main\", \"isPointwise\": true}"),
                            .configure = configure, .runtime_interface = &metal4};
    return registry->register_display_node(registry->ctx, &info, &node, error);
}
```

In a C++ project, rename the source to `.mm` and change `CMakeLists.txt` as follows (a comment in the template lists the same settings):

```cmake
project(Hello LANGUAGES CXX OBJCXX)
add_library(Hello SHARED Sources/Hello.mm)
target_compile_options(Hello PRIVATE -fobjc-arc)
target_link_libraries(Hello PRIVATE FlowModule::ABI "-framework Metal" "-framework Foundation")
set_target_properties(Hello PROPERTIES CXX_VISIBILITY_PRESET hidden OBJCXX_VISIBILITY_PRESET hidden)
```

### Samplers

A sampler does not dispatch. It provides a function that Flow links into a pass of its own and calls once per output pixel. At `scale` it is the scaler, in place of Flow's filter; at other hooks it samples 1:1. Later steps join the same pass, which saves writing a texture and reading it back.

A sampler runs at `main` or later, and has no scratch textures, `bindings`, or `savedTexture`. Its function may have any name but needs the signature of `flow_sample` in the SDK's `Shaders/Include/Flow/FlowShader.h`. `FLOW_SAMPLER` checks that at compile time; Flow does not when linking, and a wrong signature is undefined behavior.

```cpp
#include "Flow/FlowShader.h"

using namespace metal;

[[visible]] float4 tint(texture2d<float> input, float2 position, float2 scale, constant void *uniforms) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    return input.sample(linear, position) * *static_cast<constant float4 *>(uniforms);
}
FLOW_SAMPLER(tint);
```

- **`prepare`** returns the library, the function's name, and optional function constants. The library must be on the given device and have that `[[visible]]` function, or Flow leaves the node out. Flow caches pipelines by the node's id and its entry's parameters, so a node must return the same function, and the same objects, every time (the SDK keeps each new set until the node is released). Each set of parameters compiles pipelines that stay until Flow quits; for parameters that only change uniforms, keep the node with [`update`](#node-types).
- **`encode`** writes the function's `uniforms` (`pass.uniformLength` bytes) on the Render thread each frame. It must not block or allocate. `pass.state` is as for a node.
- **Swift**: implement `Metal4SamplerNode` and register it with `components.register(_:)`.
- **Rust**: implement `ShaderNode` and `Metal4SamplerNode`, and register it with `components.register_sampler_node`. A `Metal4NodeObject<dyn MTLLibrary>` can hold the library.
- **C**: add `"isSampler": true` to the descriptor, point `runtime_interface` to a `FlowMetal4Sampler`, and list `FLOW_CAP_DISPLAY_SAMPLER_METAL4` in `uses` (see `flow_module.h`).

```swift
final class TintNode: Metal4SamplerNode {
    let descriptor: NodeDescriptor
    let host: ModuleHost
    // So every call returns the same library (import Synchronization).
    private let cachedLibrary = Mutex<(any MTLLibrary)?>(nil)

    init(host: ModuleHost) {
        self.host = host
        descriptor = NodeDescriptor(id: host.componentID("tint"), hook: .scaled)
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws -> Metal4SamplerFunction {
        let library = try cachedLibrary.withLock { cached in
            if let cached { return cached }
            let library = try host.makeShaderLibrary(device: device)
            cached = library
            return library
        }
        return Metal4SamplerFunction(library: library, name: "tint")
    }

    func encode(_ pass: Metal4SamplerPass) {
        pass.storeUniform(SIMD4<Float>(1, 0.9, 0.8, 1), at: 0)
    }
}
```

### Node types

A registered node, as above, is fixed; the module's own Properties control it. To let users add nodes to a list, each entry with its own parameters and one type as often as they like, register a node type (capability `node.type`):

- **The type** has an `id` (as a component id), a `title` in English, a `graph`, and `parameters`: numbers, booleans, or choices, each with a name, title, and default. Numbers need a range, which values are clamped to. `type` and `bypass` are reserved names. The type is listed in `render.node-types`; entries of `render.display-nodes` (the default graph, Display) or `render.frame-nodes` (Frame) name it in `type`.
- **`make`** runs off the main thread, possibly several at once, and may block, for example to compile. It gets the entry's normalized parameters and returns its nodes in order; entries may share node ids. Display Graph types return nodes or samplers, which run within their hook; Frame Graph types return Frame Graph nodes. If it fails, Flow leaves the entry out and the statistics show why. Flow releases the nodes on the main thread once it no longer uses them, for example after the entry is removed. It makes a Frame Graph entry again each time it builds the graph, for example for each file it opens.
- **`update`** is for the Display Graph only. When parameters change, Flow calls it on the main thread, where it must not block, to ask whether the nodes `make` returned can take the new ones. If so, `configure` gets them in `context.arguments`; the nodes must not change what `encode` reads, which an older plan may still use. Otherwise, and by default, Flow calls `make` again.
- **Frame Graph nodes** are `Metal4FilterNode`s: one output frame per input frame, of the same time, unless the node raises the frame rate. They run in one segment with Flow's own nodes. Flow lets them read the frame's planes in place (zero-copy), provides the output, commits, and waits for the GPU.
    - `pixelFormats` lists the layouts the node reads, preferred first; those of a segment's first node are what the decoder may output.
    - `prepare(input:device:)` runs in the background, once, as a node belongs to one segment. It builds pipelines and returns the output's `StreamSpec`: size, layout, and color may change, the frame rate only as below. If it fails, Flow leaves out the whole segment. In C, the output starts as a copy of the input; change only what differs.
    - `encode` runs at most once per output frame and must not block. It reads the planes of `pass.input` and writes every plane of `pass.output`. Plane `i` is `r8Unorm`, `rg8Unorm`, `r16Unorm`, or `rg16Unorm`, with samples as the layout stores them. The GPU has finished the call before, so the node may write its own shared buffers and reuse its textures; make them resident with `residencySet`.
    - **Neighboring frames** (capability `frame.node.window`): `window` is how many frames before and after the current one `encode` reads, at most 4 each. `pass.frame(-1)`, `pass.frame(1)`, and so on return their `planes` and `index`; `pass.frame(0)` is `pass.input`. Where a neighbor is missing, at the stream's start or end, a seek, or a gap, it is the nearest frame, with that frame's index. The same index is always the same frame, and a seek or a gap skips a number: keep what you compute for a frame by its `index`, not by its texture, which Flow reuses.
    - **Frame interpolation**: with `window.after` above 0, `prepare` may raise a known `frameRate`. Flow then asks for frames at that rate: the current frame is the last one at or before the output's time, and `pass.position` is where the output lies between it (0) and `pass.frame(1)` (1). With `passesInputFrames` (Rust: `passes_input_frames`), an output at an input frame's time, or without a next frame, is that input frame, without `encode`, if only the frame rate changes.
    - Where Flow lacks `frame.node.window`, a node with a window fails in `make`. If the module is no use without it, list it in the manifest's [`requires`](#manifest).
- **In Swift**, implement `NodeType` (with `graph` as `.frame` for the Frame Graph). `make` returns `[any RenderNode]`: `Metal4ShaderNode`s and `Metal4SamplerNode`s, or `Metal4FilterNode`s. Register it with `components.register(_:)`.
- **In Rust**, implement `NodeType` (with `graph` returning `NodeGraph::Frame`). `make` returns `EntryNode`s from `EntryNode::shader`, `sampler`, or `filter`. Register it with `components.register_node_type`.
- **In C**, fill a `FlowNodeType` for `register_node_type`; `make` adds nodes with `FlowNodeSink.add_display_node` or `add_frame_node` (see `flow_module.h`).

Flow refuses a node of the other graph. In tests, `TestHost`'s `nodeType(_:)` (Rust: `node_type`) checks parameters as Flow does, and `make`, or `makeFilterNodes` (`make_filter_nodes`) for the Frame Graph, runs on another thread. Swift's `TestFilterNode` runs on the GPU (see [Testing](#swift-and-c)).

```swift
struct Passes: NodeType {
    let host: ModuleHost
    var id: String { host.componentID("passes") }
    var title: String { "Passes" }
    var parameters: [NodeParameter] {
        [NodeParameter(name: "count", title: "Count", kind: .number(1...3, isInteger: true), defaultValue: .int(1))]
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        (0..<Int(arguments["count"]?.double ?? 1)).map { _ in InvertNode(host: host) }
    }
}
```

## Testing

Use both kinds of test. **Unit tests** call the module from a fake Flow in its own language: they are fast and check one component at a time. **`flow-module test`** loads the packed `.flowmodule` with Flow's own loader and checks what every module must pass.

### Swift and C

`TestHost` in `FlowModuleSDKTesting` is a fake Flow. It loads and activates the module and calls its components through the C ABI, as Flow does:

```swift
import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
@testable import Hello
import Testing

@MainActor
struct HelloTests {
    @Test func readsHelloURLs() throws {
        let host = try TestHost(HelloModule.self)
        try host.activate()
        let source = try host.open(#require(URL(string: "hello://world")))
        #expect(try source.read(count: 8, at: 0) == Array("hello".utf8))
    }

    // activate also registers the InvertNode(host: host) above.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func inverts() throws {
        let host = try TestHost(HelloModule.self, resources: Bundle.module.resourceURL)
        try host.activate()
        let invert = try #require(host.displayNode("invert"))
        let output = try invert.render(TestImage(width: 2, height: 1, fill: SIMD4(1, 0.5, 0, 1)))
        #expect(output.pixels == [SIMD4(0, 0.5, 1, 1), SIMD4(0, 0.5, 1, 1)])
        #expect(try invert.encodeAllocations(TestImage(width: 2, height: 1)) == 0)
    }
}
```

**The host**

- `TestHost(HelloModule.self)` calls the module's entry point. The module id is the `id` of the first `flowmodule.json` above the test file, so `activate` fails if the manifest and the code disagree. Outside a package, pass `moduleID:`.
- The tests of the C template use `TestHost()`, which calls the `flow_module_v0` of the C target they link; the rest is the same. A C target has no `Bundle.module`: its metallib is in `<package>_<target>.bundle` next to the test bundle:

    ```swift
    private final class TestBundle {}

    let products = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent()
    let host = try TestHost(resources: Bundle(url: products.appending(path: "Hello_Hello.bundle"))?.resourceURL)
    ```

- `capabilities` acts as an older Flow that lacks some; `storage` is the directory of `storageDirectory()`; `resources` is what `resourcesDirectory()` returns. A metallib that `FlowMetalLibrary` compiled is in `Bundle.module.resourceURL` of the module's target, which the tests get through `@testable import`. The module itself must not use `Bundle.module`.
- `mediaSource("source")`, `demuxer(_:)`, `videoDecoder(_:)`, `audioDecoder(_:)`, `subtitleDecoder(_:)`, `displayNode(_:)`, `nodeType(_:)`, and `property(_:)` return a registered component by its name without the module's id; `mediaSources` and so on return all. `open(_:)` picks a media source by scheme, as Flow does. Decoders record the frames, PCM, and subtitle events they output; `logs` is what the module logged.
- To find leaks, call `retire()` and let go of every object: `isDestroyed` should be `true` and `liveReferences` 0.

**Nodes**

- `render` runs a node once on the GPU and reads its output back. It needs Metal 4; skip the test elsewhere with `.enabled(if: TestDisplayNode.supportsMetal4)`. It fails if `encode` leaves a pixel of the output unwritten.
    - The `TestImage` is the input at the descriptor's hook: `r16Float` for luma and `rg16Float` for chroma, which take only the first 1 or 2 channels, else `rgba16Float`.
    - `nativeSize` and `scaledSize` default to the input's size. `properties` and `bindings` (by name) are what `configure` gets.
    - A sampler's function is linked into a kernel that calls `flow_sample` once per pixel, as Flow samples 1:1.
- `TestImage.storage` sets how the texture of an input or binding holds its pixels, for `render`, `encodeAllocations`, and `gpuTimes`. `.float(.r16Float)` and so on are that format. `.decoded(bitDepth: 10)` is a decoded plane, 10-bit integers in the low bits of `r16Unorm`, which `pass.input.multiplier` scales to normalized values; use it to check that the node applies the multiplier. It works only for the input at a plane hook and for the bindings `LUMA`, `CHROMA`, and `CHROMA_SCALED`. What `render` returns keeps the format the node wrote, so passing it to the next node, as input or binding, matches Flow:

    ```swift
    let luma = TestImage(width: 2, height: 1, fill: SIMD4(repeating: 0.5), storage: .decoded(bitDepth: 10))
    let statistics = try node.render(luma)                                    // savedTexture, r16Float
    let output = try reader.render(luma, bindings: ["STATISTICS": statistics]) // binds r16Float
    ```

- `encodeAllocations` returns how often one `encode` allocates on its thread, which should be 0; the GPU does not run. Metal's own allocations count, and its debug layer (`MTL_DEBUG_LAYER`) allocates in every call: measure without it. It fails while a malloc logger such as `MallocStackLogging` is installed.
- `gpuTimes(_:frames:)` runs one frame `frames` times with the arguments of `render` and returns the GPU time of each, for a module's benchmark; `TestFilterNode.gpuTimes` does the same. Each run waits for the one before, reuses the textures and uniforms, and does not read the output back. Compare the minimum or the median, as the first frames are slower, and turn Metal's validation off. For a chain of nodes, feed each the output `render` gave for the one before, and add up the times:

    ```swift
    let times = try node.gpuTimes(TestImage(width: 1920, height: 1080), scaledSize: PixelSize(width: 3840, height: 2160), frames: 60)
    print(times.min() ?? .zero)
    ```

- A Frame Graph node (`TestFilterNode`) runs on IOSurface-backed `CVPixelBuffer`s: `run(_:)` runs one frame, for each frame of a `window`. For a node that reads different frames or keeps something between them, `makeSegment` prepares it once, and `encode` runs one output with the window's frames, in time order. `indices` are their `index`: repeat one for an edge, skip one for a gap, and leave them out for frames new to the node. `encodeAllocations` takes the same arguments. Which frames and positions Flow picks is not part of it; watch that in Flow:

    ```swift
    let segment = try node.makeSegment(input: first, frameRate: Rational(24, 1)) // segment.output.frameRate is 48
    let (output, gpuTime) = try segment.encode([first, second], indices: [1, 2], position: 0.5)
    #expect(try segment.encodeAllocations([first, second], position: 0.5) == 0)
    ```

- To choose the textures yourself, `configure` the node, then run one pass with `run(input:textures:)`, which returns the output texture. `output` replaces the new output, for example with a drawable (it needs `shaderWrite`); `uniforms`, a shared `MTLBuffer`, replaces the 256 bytes Flow gives, to check what `encode` wrote. Both must be on the system's default `MTLDevice`. `bindings`, `headroom`, and `frameInfo` are those of `pass`. `encodeAllocations(input:textures:)` takes `bindings`, `output`, and `uniforms` too.

### Rust

`TestHost` is in the crate's feature `testing`, with the names of the Swift one (`media_source("source")`, `open`, `logs`, `live_references`, `is_destroyed`, and so on). The template enables the feature in `[dev-dependencies]`. Tests go into `tests/`, so `crate-type` includes `rlib`:

```rust
use flow_module_sdk::ModuleError;
use flow_module_sdk::testing::TestHost;
use hello::HelloModule;

#[test]
fn reads_hello_urls() -> Result<(), ModuleError> {
    let host = TestHost::new::<HelloModule>()?;
    host.activate()?;
    let source = host.open("hello://world")?;
    let mut bytes = [0; 8];
    assert_eq!(source.read(&mut bytes, 0)?, 5);
    Ok(())
}
```

- `TestHost::new::<HelloModule>()` takes the module id from `flowmodule.json` in the package's directory (`CARGO_MANIFEST_DIR`). `TestHost::builder()` also sets `module_id`, `capabilities`, `storage`, and `resources` before `load::<HelloModule>()`.
- `host.packet(track, bytes)` makes a packet for a decoder. Decoders record frames, PCM, and subtitle events.
- Nodes have `configure`, `prepare`, and `set_quality`, and samplers `encode_uniforms`, which writes the uniforms. A `TestFilterNode` has `prepare`, `window`, and `passes_input_frames`. `flow-module test` checks `encode`. `cargo test` compiles no shaders: `flow-module build` writes the metallib that `prepare` needs to `.build/flow-module/`, so build first and point `resources` there:

    ```rust
    use flow_module_sdk::objc2_metal::MTLCreateSystemDefaultDevice;
    use flow_module_sdk::testing::TestHost;
    use flow_module_sdk::*;
    use hello::HelloModule;

    #[test]
    fn prepares_invert() -> Result<(), ModuleError> {
        let resources = concat!(env!("CARGO_MANIFEST_DIR"), "/.build/flow-module");
        let host = TestHost::builder().resources(resources).load::<HelloModule>()?;
        host.activate()?;
        let invert = host.display_node("invert").expect("activate registers it");
        let size = PixelSize { width: 64, height: 64 };
        let input = NodeSpec { size, pixel_format: TextureFormat::Rgba16Float, offset: [0.0, 0.0] };
        assert_eq!(invert.configure(&input, &NodeContext::new(Hook::Main, size, size))?, input.into());
        invert.prepare(&MTLCreateSystemDefaultDevice().expect("a Metal device"))
    }
    ```

- Set the other fields of `NodeContext::new(hook, native_size, scaled_size)`, such as `properties` and `bindings`, directly.

### C++

`Tests/<Name>Tests.cpp` in the template is a minimal fake Flow: a complete `FlowHost` (log, errors, `FlowRef`, `module_id`) and a registry that records ids and, as Flow, refuses those that do not start with the module's id. Its `main` activates the module and checks the log and the registered ids. Run it with `ctest --test-dir .build/cmake`; it times out after 30 seconds.

### `flow-module test`

```sh
flow-module build
flow-module test     # or flow-module test <file>
```

This checks `.build/flow-module/<id>-<version>.flowmodule`, or the file given, with Flow's loader. Each check runs in a process of its own, so a crash or a hang (over 60 seconds) fails only that check:

| Check | What it tests |
| --- | --- |
| `activate` | The module loads and activates, and Flow refuses none of its registrations: each capability is in `uses`, each id starts with the module's id and a `.`, and none repeats. Deactivated and activated again, it registers the same components |
| `destroy` | After an uninstall, Flow lets go of everything and the module's `destroy` runs, so the module holds no `FlowRef` of its own |
| `nodes` | Every Metal 4 node and sampler configures for a 64x64 input scaled to 128x128, its `bindings` of the input's spec, and then prepares. This includes those each Display Graph node type makes with every combination of its choices and booleans (over 64 combinations, each value once). A node whose `configure` fails is [left out](#rules) but still prepared, to check its shaders. An output for which Flow would leave the node out (missing channels, or from `scale` on a wrong size or an offset) fails. `make` may fail for options other than the defaults |
| `encode` | Every Metal 4 node without `bindings` that is not left out (of node types, with default parameters only) runs one frame through Flow's adapter, a sampler linked into a kernel that calls `flow_sample` once per pixel. With Metal's API and shader validation, it causes no error and writes the whole output; without them, a second `encode` in the same encoder allocates nothing |
| `frame-encode` | The nodes each Frame Graph node type makes with default parameters run 4 frames of 64x64 at 24 fps in Flow's segment, enough for an interpolator to encode, without an error from Metal's API and shader validation |
| `requires` | Flow does not load the module if its manifest `requires` a capability Flow lacks |

- If `activate` fails, the checks that need it are skipped (`activate failed`). Checks of capabilities the module does not use are skipped, as are the node checks without a Metal 4 GPU.
- `flow-module-conformance`, which runs the checks, is installed with `flow-module`. If it is neither next to `flow-module` nor in `PATH`, pass `--runner`.
- `--scenario <name>` (repeatable) runs only the checks named; `--scenarios <dir>` runs those in a directory instead. `--spec` is for authors of a language's SDK: it runs the scenarios of `SDK/conformance/SPEC.md`, against a module that implements its example and observation functions.

## Build and package

| Command | What it does |
| --- | --- |
| `flow-module build` | Builds the project for arm64 in release, by its `Package.swift`, `Cargo.toml`, or `CMakeLists.txt`, and packs it into `.build/flow-module/<id>-<version>.flowmodule`, removing those of other versions |
| `flow-module verify [<file>]` | Checks a `.flowmodule` or an extracted bundle by the rules Flow installs by |
| `flow-module test [<file>]` | Checks the module with Flow's loader (see [Testing](#flow-module-test)) |
| `flow-module run [<file>]` | Builds the project unless a file is given, opens a new Flow with it through `--module` (see [launch arguments](cli.md#flowapp-launch-arguments)), and returns when Flow quits |
| `flow-module install [<file>]` | Opens the `.flowmodule` in Flow, which installs it once you confirm, as from Finder |
| `flow-module pack --binary <dylib> --manifest <flowmodule.json>` | Packs a module built some other way, by default into the current directory |
| `flow-module checksum <file>...` | Prints SHA-256 checksums |
| `flow-module catalog lint [<file>]` | Checks the [Community Modules](#community-modules) list, by default `community/modules.json`, then downloads each module, compares its SHA-256 and manifest, and checks it as `verify` does. `--offline` checks only the list |
| `flow-module help <command>` | Prints a command's options |
| `flow-module --version` | Prints the ABI, the SDK versions `init` uses, and the supported capabilities |

Commands exit with 0 on success, 64 for invalid arguments, and 1 for any other failure.

- Without a file, `verify`, `test`, and `install` take the one `build` packed for the project in the current directory or at `--package-path`. `build` and `run` also take `--package-path`.
- If the project has several dynamic libraries, choose one with `--product`: a SwiftPM product, a Rust library, or a CMake target. `version` in `Cargo.toml` must match the manifest's. CMake builds in `.build/cmake/`.
- `build` and `pack` take `--output <file>`; `--resources <dir>`, copied to `Contents/Resources/`; and `--framework <dylib>` (repeatable), copied to `Contents/Frameworks/`, to be linked as `@loader_path/../Frameworks/`. `run` takes the last two.
- `run` and `install` use the Flow.app given with `--app`, by default the one Launch Services knows.
- `build` copies the resources of the product's SwiftPM targets (`resources:` in `Package.swift`), such as a file of weights, to the top level of `Contents/Resources/`, where `resourcesDirectory()` finds them. With Cargo and CMake, use `--resources`.
- `build` copies `LICENSE`, `LICENSE.txt`, or `LICENSE.md` from the project's root to `Contents/Resources/`. Licenses such as MIT require their notice in every copy; if the module carries third-party code or weights, include their notices too. With `pack`, add the file through `--resources`.
- `build` removes local symbols from the packed dylib with `strip -x`, which about halves a Swift module, and keeps them in `<id>-<version>.dSYM` next to it. `pack` strips nothing, so it suits debug builds.
- A user's crash report has only offsets into the module: the number after `+` on the `libHello.dylib` line. Look up the function with `atos -arch arm64 -o <id>-<version>.dSYM -offset $(printf 0x%x <offset>)`; the offset must be hexadecimal. Builds with debug information, SwiftPM's default, also give the file and line. Building the same version again replaces the `.dSYM`, so keep it with the `.flowmodule` you publish; the release does not need it.
- Packing signs the dylibs again with `codesign -s -` and runs `verify`.

`verify` checks the following. Loading with `--module` checks only `abi` and `requires`, so run `verify` before publishing a bundle you packed yourself.

- The manifest is valid, and its id follows the rules.
- The binary is arm64, needs no newer macOS than this Mac runs, and exports `flow_module_v<abi>`. Flow supports the `abi` and everything in `requires`; `build` checks those before it builds.
- Every dependency outside the system is in `Contents/Frameworks/`, linked through `@loader_path`, with distinct install names. No symlink leads out of the bundle.
- Every dylib has an intact signature; ad hoc is enough.
- Each `.metallib` in `Contents/Resources/` is a regular file and a Metal library.
- The zip has no absolute path, `..`, repeated name, or entry below a symlink.
- Without `LICENSE`, `LICENSE.txt`, or `LICENSE.md` in `Contents/Resources/`, `verify` only warns. [Community Modules](#community-modules) must have one.

## Manifest

`flowmodule.json`:

```json
{
  "id": "com.example.hello",
  "name": "Hello",
  "version": "0.1.0",
  "abi": 0,
  "requires": ["media.source"],
  "placement": "last",
  "license": "MIT",
  "repository": "https://github.com/example/hello"
}
```

| Key | Meaning |
| --- | --- |
| `id` | Required. Reverse DNS: at least two labels of ASCII letters, digits, and `-`, 255 bytes at most. Also the module's directory name and the prefix of its component ids |
| `name` | Required. The name Flow shows |
| `version` | Required. SemVer |
| `abi` | Required. The ABI version, matching the entry point `flow_module_v<abi>` |
| `requires` | Capabilities without which Flow does not load the module. For any not listed here, registering the component fails in `activate` |
| `provides` | What the module offers: `codecs` (FFmpeg codec names), `schemes`, and `runtimes` |
| `placement` | Place in the preference order: `"first"`, `"last"` (default), `{"before": "<id>"}`, or `{"after": "<id>"}` |
| `license` | An SPDX license expression |
| `repository` | An https URL |

Capabilities are strings here, such as `media.source` or `video.decoder`, for Swift's and Rust's `Capability` and C's `FLOW_CAP_*`. Unknown keys are ignored.

## `.flowmodule`

A zip with `Contents/` at its root:

```
Contents/
├── flowmodule.json
├── MacOS/<binary>.dylib   # the module; exactly one dylib here
├── Frameworks/            # dylibs it brings along (optional)
└── Resources/             # resources (optional), such as a metallib and LICENSE
```

## Publish

Attach the `<id>-<version>.flowmodule` from `flow-module build` to a GitHub release. Users can then install it and check for updates by its GitHub URL.

- The version comes from the file's name, so tags can have any form, such as `v1.2.0` or `av1-v1.2.0`. Flow looks at the 100 most recent releases and skips drafts and prereleases.
- One repository can publish several modules, each in releases of its own or together in one.
- Users can enter these URLs:
    - `https://github.com/<owner>/<repo>`: the latest version, if the repository has one module.
    - `.../releases/tag/<tag>`: the module of that release, if it has one.
    - `.../tree/<ref>/<path>`: a module's folder; installs the latest version of the id in its `flowmodule.json`. Use it for repositories with several modules. `<ref>` cannot contain `/`; for such a branch, use a tag or a commit SHA.
    - `.../releases/download/<tag>/<file>.flowmodule`: that file.
- A file not named `<id>-<version>.flowmodule` installs only by its own URL, or by its release's if it is the only `.flowmodule` there. **Check for Updates** does not find it.

## Community Modules

Users can install the modules listed in [Community Modules](https://flow.lanstar.dev/modules) directly from **Settings > Modules**, or with the Install button there, which is a [`flow://install`](cli.md#install-a-module) link.

1. [Publish](#publish) the `.flowmodule` in a release. Its URL must be https and must not change later.
2. Open a PR that adds an entry to `modules` in `community/modules.json`:

    ```json
    {
      "id": "com.example.hello",
      "name": "Hello",
      "description": "Says hello in the console.",
      "version": "0.1.0",
      "abi": 0,
      "url": "https://github.com/example/hello/releases/download/v0.1.0/com.example.hello-0.1.0.flowmodule",
      "sha256": "<output of flow-module checksum>",
      "repository": "https://github.com/example/hello",
      "license": "MIT"
    }
    ```

    `description` is one English sentence. `id`, `name`, `version`, `abi`, `license`, and `repository` must match the module's `flowmodule.json`, which therefore needs `license` and `repository`. The module must carry its `LICENSE` (see [Build and package](#build-and-package)).
3. Check it with `flow-module catalog lint` at the repository's root; CI runs the same on the PR.

- For a new version, open a PR that updates `version`, `url`, and `sha256`. Modules installed from the list update only by the list.
- A listing means the module was reviewed. It is not a signature, and the module still runs with Flow's permissions.

## Versions

- **ABI**: the major in `flow_module_v<major>` goes up only for breaking changes and is independent of Flow's version. ABI 0 is a preview and may change in any release.
- **Capability**: new features arrive as new capabilities, which leave older modules working. Those starting with `x-` carry no stability promise.
- **SDK**: the major of `flow-module-sdk` equals the ABI major; the minor goes up with new capabilities or products, such as a plugin. A dependency with `from:` gets the updates of the same ABI. The Rust crates `flow-module-sdk` and `flow-module-sdk-sys` follow the same rule, but Cargo treats each 0.x minor as incompatible: during ABI 0, raise the version by hand to get new capabilities.
- **Shader headers**: the SDK's `Shaders/Include/Flow/` is the same as Flow's, and `FLOW_SHADER_ABI_MAJOR` covers source compatibility only. `FlowFrameInfo` only gains fields; those an older Flow does not provide read as 0. Cargo and CMake projects compile shaders with the headers inside `flow-module`.
- **`flow-module`** is released with Flow under the same version. If `verify` or `build` reports that `requires` names a capability it does not support, the name is misspelled (the message suggests a similar one), or the tool is older than the module's SDK. Compare the capabilities in the message, then update `flow-module`.

## FAQ

- **`'Flow/ShaderABI.h' file not found`**: the target lacks `exclude: ["Shaders"]`, so SwiftPM compiled the `.metal` files itself.
- **`Display Graph shaders need Xcode's Metal Toolchain`**: install Xcode, then run `xcodebuild -downloadComponent MetalToolchain`.
- **The console shows "Class ... is implemented in both"**: if the class name contains `FlowModuleSDK`, a module's `Package.swift` lacks the SDK's `moduleAliases` (see [Swift](#swift)); `flow-module build` warns too, and prints the value to add. Otherwise two modules have targets of the same name; rename one.
- **`... is not in the module's uses`**: a registered component's capability is missing from the module's `uses` (C: `FlowModule.uses`). Add it.
- **`... .size is 0; set it to sizeof(...)`**: a C or C++ vtable or struct lacks its `size`.
- **Developing against a local SDK**: `flow-module init --sdk <checkout>` creates a project that uses the SDK in a Flow checkout. To change an existing project:
    - Swift and C: make the dependency `.package(path: "<checkout>/Packages/ModuleSDK")`, and change `package: "flow-module-sdk"` to `package: "ModuleSDK"`, as a local package is named after its directory.
    - Rust: add `flow-module-sdk = { path = "<checkout>/SDK/rust/flow-module-sdk" }` under `[patch.crates-io]` in `Cargo.toml`.
    - CMake: add `set(FETCHCONTENT_SOURCE_DIR_FLOW_MODULE_SDK "<checkout>/Packages/ModuleSDK")` before `FetchContent_MakeAvailable`.
