//! Display Graph nodes, as flow_module.h's FlowDisplayNode carries them, run by Flow's Metal 4 runtime.

use crate::abi::{AbiStruct, bytes, drop_context, flow_str, guard, into_context, report, slice};
use crate::error::ModuleError;
use crate::frame::Metal4FilterNode;
use crate::host::ModuleHost;
use crate::media::PixelSize;
use crate::node_type::{NodeParameter, typed_arguments};
use crate::registry::ComponentVTable;
use flow_module_sdk_sys::*;
use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2_metal::{
    MTL4ComputeCommandEncoder, MTLDevice, MTLFunctionConstantValues, MTLLibrary, MTLPixelFormat, MTLResidencySet,
    MTLTexture,
};
use std::any::Any;
use std::collections::BTreeMap;
use std::ffi::c_void;
use std::ptr;
use std::sync::{Arc, Mutex, PoisonError};

/// A plane of the decoded picture, by the kind of samples it holds (mpv `LUMA`, `CHROMA`, `ALPHA`, `RGB`, `XYZ`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum VideoPlane {
    Luma,
    /// Cb and Cr in one texture.
    Chroma,
    Alpha,
    Rgb,
    Xyz,
}

/// Where in the display pipeline a node runs (mpv's hooks); the picture at it is the node's input.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Hook {
    /// One decoded plane.
    Plane(VideoPlane),
    /// One plane at luma size, after chroma upsampling: only `Chroma` and `Alpha`.
    PlaneScaled(VideoPlane),
    Native,
    Main,
    Linear,
    Sigmoid,
    /// mpv `PREKERNEL`: right before the scaler, in its light.
    PreKernel,
    /// The scaler: at most one node runs here, and writes `NodeContext::scaled_size`.
    Scale,
    /// mpv `POSTKERNEL`: right after the scaler, at the output size.
    PostKernel,
    Scaled,
    Tonemap,
    Output,
    Overlay,
    Dither,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum NodeColorSpace {
    YCbCr,
    NonlinearRgb,
    LinearRgb,
}

/// Format of a texture a node reads, writes, or has as scratch. Metal reads a channel the format lacks as 0, and a
/// missing alpha as 1.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TextureFormat {
    R16Float,
    Rg16Float,
    Rgba16Float,
    R32Float,
    Rg32Float,
    Rgba32Float,
}

impl TextureFormat {
    pub fn metal(self) -> MTLPixelFormat {
        match self {
            Self::R16Float => MTLPixelFormat::R16Float,
            Self::Rg16Float => MTLPixelFormat::RG16Float,
            Self::Rgba16Float => MTLPixelFormat::RGBA16Float,
            Self::R32Float => MTLPixelFormat::R32Float,
            Self::Rg32Float => MTLPixelFormat::RG32Float,
            Self::Rgba32Float => MTLPixelFormat::RGBA32Float,
        }
    }
}

/// What a node is and where it runs; constant. Textures are named as in mpv (`MAIN`, `NATIVE`, `LUMA`, …), or as a node
/// saved them; names are shared by every node, the user's shaders' too.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct NodeDescriptor {
    /// Unique among the module's nodes, under its id; names the node in Flow's statistics.
    pub id: String,
    pub hook: Hook,
    /// Each output pixel depends only on the same input pixel, at the same size.
    pub is_pointwise: bool,
    /// `false` for a node that reads only `bindings`; its input may then hold another texture.
    pub reads_input: bool,
    /// The color space it needs; `None` takes whatever its hook has. A hook in another space leaves the node out.
    pub color_space: Option<NodeColorSpace>,
    /// Number of quality levels (`ShaderNode::set_quality`), at least 1.
    pub quality_levels: u32,
    /// Properties `configure` reads from `NodeContext::properties`; Flow configures again when one changes.
    pub properties: Vec<String>,
    /// Textures it reads besides its input (mpv `BIND`), in `Metal4NodePass::bindings`' order; Flow leaves the node
    /// out while one is not available.
    pub bindings: Vec<String>,
    /// Writes its output under this name for later nodes to bind (mpv `SAVE`), leaving the picture at its hook as it
    /// was, at any size; `None` replaces the picture.
    pub saved_texture: Option<String>,
}

impl NodeDescriptor {
    /// A node that reads its input and replaces the picture, with one quality level; set the other fields with
    /// `NodeDescriptor { is_pointwise: true, ..NodeDescriptor::new(id, Hook::Main) }`.
    pub fn new(id: impl Into<String>, hook: Hook) -> Self {
        Self {
            id: id.into(),
            hook,
            is_pointwise: false,
            reads_input: true,
            color_space: None,
            quality_levels: 1,
            properties: Vec::new(),
            bindings: Vec::new(),
            saved_texture: None,
        }
    }
}

/// A node's input or output texture.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NodeSpec {
    pub size: PixelSize,
    /// One channel for a decoded luma plane, two for chroma.
    pub pixel_format: TextureFormat,
    /// Where its samples sit relative to the source's, as a fraction of the picture (mpv `NAME_off` in texels).
    pub offset: [f64; 2],
}

/// A node's state for one plan (`NodeTextures::state`).
pub type NodeState = Arc<dyn Any + Send + Sync>;

/// What a node's pass writes, and what it reads in one plan (`ShaderNode::configure`).
#[derive(Debug, Clone)]
pub struct NodeTextures {
    /// Its format holds every channel of the picture at the hook, or Flow leaves the node out: `R16Float` is enough for
    /// luma, `Rg16Float` for chroma. With `NodeDescriptor::saved_texture`, any.
    pub output: NodeSpec,
    /// Textures Flow makes for the pass alone, e.g. between its dispatches (`Metal4NodePass::scratch`).
    pub scratch: Vec<ScratchTexture>,
    /// What `encode` reads in this plan (`Metal4NodePass::state`), e.g. values from `NodeContext`; `None` for none. Flow
    /// drops it on the main thread once the GPU finished the plan's frames. Needs `Capability::DISPLAY_NODE_STATE`.
    pub state: Option<NodeState>,
}

impl NodeTextures {
    /// `output` without scratch textures or state; `(*input).into()` for an output like the input.
    pub fn new(output: NodeSpec) -> Self {
        Self { output, scratch: Vec::new(), state: None }
    }
}

/// The same state by identity.
impl PartialEq for NodeTextures {
    fn eq(&self, other: &Self) -> bool {
        let address = |state: &Option<NodeState>| state.as_ref().map(|state| Arc::as_ptr(state).cast::<()>());
        self.output == other.output && self.scratch == other.scratch && address(&self.state) == address(&other.state)
    }
}

impl From<NodeSpec> for NodeTextures {
    fn from(output: NodeSpec) -> Self {
        Self::new(output)
    }
}

/// A texture of a node's own within its pass: private, shader read and write. Its memory holds other textures outside
/// the pass, so its contents are undefined when the pass starts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ScratchTexture {
    pub size: PixelSize,
    pub format: TextureFormat,
}

/// A Property's value as JSON, as Flow's MCP server shows it: times in seconds, sizes `{width, height}`.
#[derive(Debug, Clone, PartialEq)]
pub enum PropertyValue {
    Null,
    Bool(bool),
    Int(i64),
    Double(f64),
    String(String),
    Array(Vec<Self>),
    Object(BTreeMap<String, Self>),
}

impl PropertyValue {
    /// A number as `f64`, an `Int` too: a whole `Double` may arrive as an `Int`.
    pub fn as_f64(&self) -> Option<f64> {
        match *self {
            Self::Int(value) => Some(value as f64),
            Self::Double(value) => Some(value),
            _ => None,
        }
    }
}

/// What `ShaderNode::configure` knows of the graph.
#[derive(Debug, Clone, PartialEq)]
pub struct NodeContext {
    pub hook: Hook,
    /// Size of `NATIVE`, without binding it, which would make Flow merge the planes into a texture each frame: that of
    /// the picture the Display Graph gets, which a Frame Graph node may have resized, unless a node before this one at
    /// `plane(luma)` or `native` resized it. At a plane hook, luma's size so far. The size before those nodes is each
    /// frame's `FlowFrameInfo.size`.
    pub native_size: PixelSize,
    /// The video's size in the output, in the stored picture's orientation: what `Hook::Scale` resamples to.
    pub scaled_size: PixelSize,
    /// Values of `NodeDescriptor::properties`; a Property not registered is missing.
    pub properties: BTreeMap<String, PropertyValue>,
    /// At `Hook::Tonemap`: the brightest light of the picture in cd/m²; `None` elsewhere.
    pub source_peak: Option<f64>,
    /// At `Hook::Tonemap`: the target peak in cd/m²; `None` for `Metal4NodePass::headroom` times SDR white.
    pub target_peak: Option<f64>,
    /// The textures of `NodeDescriptor::bindings`, by name.
    pub bindings: BTreeMap<String, NodeSpec>,
    /// The arguments of the entry whose `NodeType::make` made the node, as `make` or `update` got them; empty for a
    /// registered node.
    pub arguments: BTreeMap<String, PropertyValue>,
}

impl NodeContext {
    /// At `hook`, for a picture of `native_size`, shown at `scaled_size`, with no properties, peaks, bindings, or arguments; set those as fields.
    pub fn new(hook: Hook, native_size: PixelSize, scaled_size: PixelSize) -> Self {
        Self {
            hook,
            native_size,
            scaled_size,
            properties: BTreeMap::new(),
            source_peak: None,
            target_peak: None,
            bindings: BTreeMap::new(),
            arguments: BTreeMap::new(),
        }
    }
}

/// A Display Graph node: one pass of GPU work at its hook, run by the runtime its subtrait names. A pass of several
/// dispatches is one node, its intermediate textures scratch textures; nodes at other hooks share textures by
/// `saved_texture` and `bindings`. Its methods take `&self`, as Flow may call several at once.
pub trait ShaderNode: Send + Sync + 'static {
    /// Read once, at registration.
    fn descriptor(&self) -> NodeDescriptor;
    /// Main thread, each time the graph compiles, possibly while the Render thread encodes the node: the output for
    /// `input`, e.g. twice its size to upscale (at `Hook::Scale`, only `scaled_size`; after it, only the input's size,
    /// without an offset), and the scratch textures its pass uses. Fail to leave the node out of this plan, e.g. when
    /// `context.scaled_size` needs no upscaling; check here what needs no device, such as the shader library in
    /// `ModuleHost::resources_directory`. `prepare` must not depend on it: `flow-module test` also prepares a node left
    /// out.
    fn configure(&self, input: &NodeSpec, context: &NodeContext) -> Result<NodeTextures, ModuleError>;
    /// Render thread, between two frames: the level to run at, 0 the highest, below `quality_levels`; levels keep the
    /// output. Must not block or allocate.
    fn set_quality(&self, _level: u32) {}
}

/// A node Flow's Metal 4 runtime runs alone in its pass (`ComponentRegistry::register_display_node`, capabilities
/// `DISPLAY_NODE` and `DISPLAY_NODE_METAL4`). Flow drops it on the main thread, after the module was deactivated and
/// the GPU finished every frame that ran it; until then it may be called after `deactivate`.
pub trait Metal4ShaderNode: ShaderNode {
    /// Any thread but Render, possibly concurrently, before a pipeline runs the node and again for each new one: make
    /// and cache pipeline states for `device`, thread-safely. Fail to leave the node out of later plans.
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError>;
    /// Render thread, once per frame; must not block or allocate. Sets its own pipeline state and argument table on
    /// `encoder`, dispatches, reads `pass.input` (only with `reads_input`) and writes all of `pass.output`. Flow orders
    /// the pass after those that write what it reads, or read or write what it writes, among the plan's textures and its
    /// scratch textures; other passes may run meanwhile, so a resource of its own that several of its dispatches write
    /// needs a barrier of its own, as does a dispatch that reads what an earlier one wrote. `configure` may run
    /// meanwhile on the main thread. A panic skips the rest of the pass.
    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4NodePass<'_>);
    /// Main thread, after `prepare`: buffers and textures of its own the GPU uses, made resident for each frame that
    /// runs the node; keep it until the node is dropped. `None` if none.
    fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        None
    }
}

/// A sampler Flow's Metal 4 runtime links into a pass of its own as the pass's fetch, instead of running it alone in one
/// (`ComponentRegistry::register_sampler_node`, capabilities `DISPLAY_NODE` and `DISPLAY_SAMPLER_METAL4`): at
/// `Hook::Scale` the scaler, elsewhere sampling its input 1:1; the steps after it join that pass. It has no scratch
/// textures, `bindings`, or `saved_texture`. Dropped as a `Metal4ShaderNode`.
pub trait Metal4SamplerNode: ShaderNode {
    /// Any thread but Render, possibly concurrently, before a pipeline runs the node and again for each new one: its
    /// function on `device`, with the signature of `flow_sample` in the SDK's `Shaders/Include/Flow/FlowShader.h`, which
    /// `FLOW_SAMPLER(name)` checks. The same objects each time: Flow keys its pipelines by the node's id and its entry's
    /// arguments, and the SDK keeps each new function until the node is dropped. Fail to leave the node out of later
    /// plans.
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<Metal4SamplerFunction, ModuleError>;
    /// Render thread, once per frame; must not block or allocate. Writes the function's uniforms for this frame.
    /// `configure` may run meanwhile on the main thread. A panic leaves the uniforms as they were.
    fn encode(&self, _pass: Metal4SamplerPass<'_>) {}
    /// As `Metal4ShaderNode::residency_set`: resources of its own the function reads.
    fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        None
    }
}

/// A `[[visible]]` function of a library, which Flow links into its pass as `flow_sample`.
#[derive(Debug, Clone)]
pub struct Metal4SamplerFunction {
    pub library: Retained<ProtocolObject<dyn MTLLibrary>>,
    pub name: String,
    /// Specializes the function; `None` for none.
    pub constants: Option<Retained<MTLFunctionConstantValues>>,
}

impl Metal4SamplerFunction {
    /// The same objects and name: what the bridge keeps once.
    fn is_same(&self, other: &Self) -> bool {
        let constants = |function: &Self| function.constants.as_deref().map(ptr::from_ref);
        ptr::addr_eq(&*self.library, &*other.library) && self.name == other.name && constants(self) == constants(other)
    }
}

/// One frame of a sampler's pass; valid only during `Metal4SamplerNode::encode`.
pub struct Metal4SamplerPass<'a> {
    /// As `Metal4NodePass::headroom`.
    pub headroom: f64,
    /// `NodeTextures::state` of the plan this pass is of.
    state: Option<&'a (dyn Any + Send + Sync)>,
    /// Not public, as `Metal4NodePass`'s.
    uniforms: &'a mut [u8],
}

impl<'a> Metal4SamplerPass<'a> {
    /// Writes `value` into the uniforms at `offset`, as `Metal4NodePass::store_uniform` does. Panics past
    /// `uniform_length` or unaligned.
    pub fn store_uniform<T: Copy>(&mut self, offset: usize, value: &T) {
        let (length, alignment) = (size_of::<T>(), align_of::<T>());
        assert!(offset.checked_add(length).is_some_and(|end| end <= self.uniforms.len()), "uniform past uniforms");
        assert!(offset % alignment == 0, "uniform offset not aligned");
        unsafe { self.uniforms[offset..offset + length].as_mut_ptr().cast::<T>().write_unaligned(*value) };
    }

    pub fn uniform_length(&self) -> usize {
        self.uniforms.len()
    }

    /// As `Metal4NodePass::state`.
    pub fn state<T: Any>(&self) -> Option<&'a T> {
        self.state?.downcast_ref()
    }
}

/// A node `NodeType::make` returns for an entry: of the Display Graph, a node of Flow's Metal 4 runtime or a sampler; of
/// the Frame Graph, a filter node.
pub enum EntryNode {
    Shader(Box<dyn Metal4ShaderNode>),
    Sampler(Box<dyn Metal4SamplerNode>),
    Filter(Box<dyn Metal4FilterNode>),
}

impl EntryNode {
    pub fn shader(node: impl Metal4ShaderNode) -> Self {
        Self::Shader(Box::new(node))
    }

    pub fn sampler(node: impl Metal4SamplerNode) -> Self {
        Self::Sampler(Box::new(node))
    }

    pub fn filter(node: impl Metal4FilterNode) -> Self {
        Self::Filter(Box::new(node))
    }
}

/// What `NodeType::make` returns.
impl ShaderNode for Box<dyn Metal4ShaderNode> {
    fn descriptor(&self) -> NodeDescriptor {
        (**self).descriptor()
    }

    fn configure(&self, input: &NodeSpec, context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        (**self).configure(input, context)
    }

    fn set_quality(&self, level: u32) {
        (**self).set_quality(level);
    }
}

impl Metal4ShaderNode for Box<dyn Metal4ShaderNode> {
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        (**self).prepare(device)
    }

    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4NodePass<'_>) {
        (**self).encode(encoder, pass);
    }

    fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        (**self).residency_set()
    }
}

impl ShaderNode for Box<dyn Metal4SamplerNode> {
    fn descriptor(&self) -> NodeDescriptor {
        (**self).descriptor()
    }

    fn configure(&self, input: &NodeSpec, context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        (**self).configure(input, context)
    }

    fn set_quality(&self, level: u32) {
        (**self).set_quality(level);
    }
}

impl Metal4SamplerNode for Box<dyn Metal4SamplerNode> {
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<Metal4SamplerFunction, ModuleError> {
        (**self).prepare(device)
    }

    fn encode(&self, pass: Metal4SamplerPass<'_>) {
        (**self).encode(pass);
    }

    fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        (**self).residency_set()
    }
}

/// A texture a node binds.
#[derive(Clone, Copy)]
pub struct Metal4NodeTexture<'a> {
    pub texture: &'a ProtocolObject<dyn MTLTexture>,
    /// Where its samples sit relative to the source's (`NodeSpec::offset`).
    pub offset: [f64; 2],
    /// Scales its samples to normalized code values (mpv `NAME_mul`): above 1 for a decoded plane whose samples hold
    /// fewer bits than its format, else 1.
    pub multiplier: f32,
}

/// The textures of `NodeDescriptor::bindings` in one frame, in its order; reading them allocates nothing.
#[derive(Clone, Copy)]
pub struct Metal4NodeBindings<'a>(&'a [*const FlowMetal4NodeTexture]);

impl<'a> Metal4NodeBindings<'a> {
    pub fn len(&self) -> usize {
        self.0.len()
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub fn get(&self, index: usize) -> Option<Metal4NodeTexture<'a>> {
        (index < self.len()).then(|| self.texture(index))
    }

    pub fn iter(&self) -> impl ExactSizeIterator<Item = Metal4NodeTexture<'a>> + 'a {
        let bindings = *self;
        (0..bindings.len()).map(move |index| bindings.texture(index))
    }

    /// The binding at `index`, below `len`.
    fn texture(&self, index: usize) -> Metal4NodeTexture<'a> {
        // Metal4NodePass::new checked every entry and its texture.
        let binding = unsafe { FlowMetal4NodeTexture::read(self.0[index]) };
        Metal4NodeTexture {
            texture: unsafe { &*binding.texture.cast() },
            offset: [binding.offset_x, binding.offset_y],
            multiplier: binding.multiplier,
        }
    }
}

/// One frame of a node's pass; valid only during `Metal4ShaderNode::encode`.
pub struct Metal4NodePass<'a> {
    /// The picture at its hook. Without `NodeDescriptor::reads_input`, its memory may hold another texture: do not
    /// bind it.
    pub input: Metal4NodeTexture<'a>,
    /// The textures of `NodeDescriptor::bindings`, in its order.
    pub bindings: Metal4NodeBindings<'a>,
    /// The textures of `NodeTextures::scratch`, in its order.
    pub scratch: &'a [&'a ProtocolObject<dyn MTLTexture>],
    /// Its `NodeSpec` size, or the drawable when the node runs last, which may then differ while the window resizes.
    pub output: &'a ProtocolObject<dyn MTLTexture>,
    /// The address of `uniform_length` bytes of shared memory the GPU reads only for this frame, which
    /// `store_frame_info` and `store_uniform` write.
    pub uniform_address: u64,
    /// The display's EDR headroom: a `Hook::Tonemap` node without `NodeContext::target_peak` maps to it times SDR
    /// white.
    pub headroom: f64,
    /// `NodeTextures::state` of the plan this pass is of.
    state: Option<&'a (dyn Any + Send + Sync)>,
    /// Not public: `store_uniform` may leave padding bytes uninitialized, which safe code must not read.
    uniforms: &'a mut [u8],
    /// This frame's `FlowFrameInfo`, as Flow gave it.
    frame_info: &'a [u8],
}

impl<'a> Metal4NodePass<'a> {
    /// Bytes of `FlowFrameInfo` in this SDK's `Shaders/Include/Flow/ShaderABI.h`: what `store_frame_info` writes.
    pub const FRAME_INFO_LENGTH: usize = 48;
    /// `FlowFrameInfo`'s alignment: that of its `float4`.
    const FRAME_INFO_ALIGNMENT: usize = 16;

    /// Writes this frame's `FlowFrameInfo` (`flow::FlowFrameInfo` in `Shaders/Include/Flow/ShaderABI.h`),
    /// `FRAME_INFO_LENGTH` bytes, into the uniforms at `offset`, a multiple of 16: what Flow gave, zero past it when
    /// Flow is older than the SDK. Panics past `uniform_length` or unaligned.
    pub fn store_frame_info(&mut self, offset: usize) {
        let given = self.frame_info;
        let target = self.uniform(offset, Self::FRAME_INFO_LENGTH, Self::FRAME_INFO_ALIGNMENT);
        let count = given.len().min(Self::FRAME_INFO_LENGTH);
        target[..count].copy_from_slice(&given[..count]);
        target[count..].fill(0);
    }

    /// Writes `value` into the uniforms at `offset`, a multiple of its alignment, as the shader's struct lays it out
    /// (`#[repr(C)]`); its padding bytes, if any, are left uninitialized. Panics past `uniform_length` or unaligned.
    pub fn store_uniform<T: Copy>(&mut self, offset: usize, value: &T) {
        let target = self.uniform(offset, size_of::<T>(), align_of::<T>());
        unsafe { target.as_mut_ptr().cast::<T>().write_unaligned(*value) };
    }

    pub fn uniform_length(&self) -> usize {
        self.uniforms.len()
    }

    /// `NodeTextures::state` of the plan this pass is of, if it is a `T`; `None` without one, or without
    /// `Capability::DISPLAY_NODE_STATE`. Allocates nothing.
    pub fn state<T: Any>(&self) -> Option<&'a T> {
        self.state?.downcast_ref()
    }

    /// The uniforms, to read back what was stored.
    ///
    /// # Safety
    /// No `store_uniform` of this pass wrote a type with padding bytes, so every byte is initialized.
    pub unsafe fn uniforms(&self) -> &[u8] {
        self.uniforms
    }

    /// `length` bytes of `uniforms` at `offset`, checked.
    fn uniform(&mut self, offset: usize, length: usize, alignment: usize) -> &mut [u8] {
        assert!(offset.checked_add(length).is_some_and(|end| end <= self.uniforms.len()), "uniform past uniforms");
        assert!(offset % alignment == 0, "uniform offset not aligned");
        &mut self.uniforms[offset..offset + length]
    }

    /// `pass`'s frame; `None` if Flow left out a texture.
    ///
    /// # Safety
    /// What `pass` points to is Flow's, valid for `'a`.
    unsafe fn new(pass: &FlowMetal4NodePass) -> Option<Self> {
        let texture = |raw: FlowMTLTexture| unsafe { raw.cast::<ProtocolObject<dyn MTLTexture>>().as_ref() };
        let bindings = unsafe { slice(pass.bindings, pass.binding_count) };
        let bound = |binding: &*const FlowMetal4NodeTexture| {
            !binding.is_null() && !unsafe { FlowMetal4NodeTexture::read(*binding) }.texture.is_null()
        };
        let scratch = unsafe { slice(pass.scratch, pass.scratch_count) };
        if bindings.len() != pass.binding_count as usize
            || scratch.len() != pass.scratch_count as usize
            || !bindings.iter().all(bound)
            || scratch.iter().any(|texture| texture.is_null())
        {
            return None;
        }
        let uniforms = if pass.uniforms.is_null() {
            &mut []
        } else {
            unsafe { std::slice::from_raw_parts_mut(pass.uniforms.cast::<u8>(), pass.uniform_length as usize) }
        };
        Some(Self {
            input: Metal4NodeTexture {
                texture: texture(pass.input)?,
                offset: [pass.input_offset_x, pass.input_offset_y],
                multiplier: pass.input_multiplier,
            },
            bindings: Metal4NodeBindings(bindings),
            // Checked above: every entry is a texture, which a reference has the layout of.
            scratch: unsafe { std::slice::from_raw_parts(scratch.as_ptr().cast(), scratch.len()) },
            output: texture(pass.output)?,
            uniforms,
            uniform_address: pass.uniform_address,
            headroom: pass.headroom,
            // Only this SDK's `write` makes a state, a boxed `NodeState`.
            state: unsafe { pass.state.cast::<NodeState>().as_ref() }.map(|state| &**state),
            frame_info: unsafe { slice(pass.frame_info.cast::<u8>(), pass.frame_info_length) },
        })
    }
}

// MARK: ABI

const HOOKS: [(&str, Hook); 19] = [
    ("plane(luma)", Hook::Plane(VideoPlane::Luma)),
    ("plane(chroma)", Hook::Plane(VideoPlane::Chroma)),
    ("plane(alpha)", Hook::Plane(VideoPlane::Alpha)),
    ("plane(rgb)", Hook::Plane(VideoPlane::Rgb)),
    ("plane(xyz)", Hook::Plane(VideoPlane::Xyz)),
    ("plane-scaled(chroma)", Hook::PlaneScaled(VideoPlane::Chroma)),
    ("plane-scaled(alpha)", Hook::PlaneScaled(VideoPlane::Alpha)),
    ("native", Hook::Native),
    ("main", Hook::Main),
    ("linear", Hook::Linear),
    ("sigmoid", Hook::Sigmoid),
    ("pre-kernel", Hook::PreKernel),
    ("scale", Hook::Scale),
    ("post-kernel", Hook::PostKernel),
    ("scaled", Hook::Scaled),
    ("tonemap", Hook::Tonemap),
    ("output", Hook::Output),
    ("overlay", Hook::Overlay),
    ("dither", Hook::Dither),
];

impl Hook {
    /// Its name in flow_module.h; `None` for a hook Flow does not run nodes at, e.g. `PlaneScaled(Luma)`.
    pub(crate) fn abi_name(self) -> Option<&'static str> {
        HOOKS.iter().find(|(_, hook)| *hook == self).map(|(name, _)| *name)
    }

    pub(crate) fn from_abi_name(name: &str) -> Option<Self> {
        HOOKS.iter().find(|(known, _)| *known == name).map(|(_, hook)| *hook)
    }
}

impl NodeColorSpace {
    #[cfg(feature = "testing")]
    const ALL: [Self; 3] = [Self::YCbCr, Self::NonlinearRgb, Self::LinearRgb];

    pub(crate) fn abi_name(self) -> &'static str {
        match self {
            Self::YCbCr => "yCbCr",
            Self::NonlinearRgb => "nonlinearRGB",
            Self::LinearRgb => "linearRGB",
        }
    }

    #[cfg(feature = "testing")]
    pub(crate) fn from_abi_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|space| space.abi_name() == name)
    }
}

impl TextureFormat {
    const ALL: [Self; 6] =
        [Self::R16Float, Self::Rg16Float, Self::Rgba16Float, Self::R32Float, Self::Rg32Float, Self::Rgba32Float];

    /// FLOW_TEXTURE_FORMAT_*.
    pub(crate) fn raw(self) -> i32 {
        match self {
            Self::R16Float => FLOW_TEXTURE_FORMAT_R16F,
            Self::Rg16Float => FLOW_TEXTURE_FORMAT_RG16F,
            Self::Rgba16Float => FLOW_TEXTURE_FORMAT_RGBA16F,
            Self::R32Float => FLOW_TEXTURE_FORMAT_R32F,
            Self::Rg32Float => FLOW_TEXTURE_FORMAT_RG32F,
            Self::Rgba32Float => FLOW_TEXTURE_FORMAT_RGBA32F,
        }
    }

    pub(crate) fn from_raw(raw: i64) -> Option<Self> {
        Self::ALL.into_iter().find(|format| i64::from(format.raw()) == raw)
    }

    #[cfg(feature = "testing")]
    fn channel_count(self) -> u32 {
        match self {
            Self::R16Float | Self::R32Float => 1,
            Self::Rg16Float | Self::Rg32Float => 2,
            Self::Rgba16Float | Self::Rgba32Float => 4,
        }
    }

    /// Whether it has every channel of the picture at `hook`; Flow leaves a node out whose output has not.
    #[cfg(feature = "testing")]
    pub(crate) fn holds_picture(self, hook: Hook) -> bool {
        self.channel_count()
            >= match hook {
                Hook::Plane(VideoPlane::Luma | VideoPlane::Alpha)
                | Hook::PlaneScaled(VideoPlane::Luma | VideoPlane::Alpha) => 1,
                Hook::Plane(VideoPlane::Chroma) | Hook::PlaneScaled(VideoPlane::Chroma) => 2,
                _ => 3,
            }
    }
}

impl NodeSpec {
    pub(crate) fn from_flow(spec: FlowNodeSpec) -> Result<Self, ModuleError> {
        if spec.width <= 0 || spec.height <= 0 {
            return Err(ModuleError::failed(format!("size {} × {}", spec.width, spec.height)));
        }
        let pixel_format = TextureFormat::from_raw(spec.pixel_format.into())
            .ok_or_else(|| ModuleError::failed(format!("pixel format {}", spec.pixel_format)))?;
        Ok(Self {
            size: PixelSize { width: spec.width, height: spec.height },
            pixel_format,
            offset: [spec.offset_x, spec.offset_y],
        })
    }

    pub(crate) fn flow(&self) -> FlowNodeSpec {
        FlowNodeSpec {
            width: self.size.width,
            height: self.size.height,
            pixel_format: self.pixel_format.raw(),
            offset_x: self.offset[0],
            offset_y: self.offset[1],
            ..FlowNodeSpec::empty()
        }
    }
}

impl NodeTextures {
    /// Fills `textures` as configure does, `state` too if `passes_state`; fails for more scratch textures than it has
    /// room for.
    ///
    /// # Safety
    /// `textures` is Flow's, with its `output` and `scratch_capacity` scratch textures.
    unsafe fn write(&self, textures: *mut FlowNodeTextures, passes_state: bool) -> Result<(), ModuleError> {
        let mut flow = unsafe { FlowNodeTextures::read(textures) };
        if self.scratch.len() > flow.scratch_capacity as usize {
            return Err(ModuleError::failed(format!(
                "{} scratch textures, Flow takes {}",
                self.scratch.len(),
                flow.scratch_capacity
            )));
        }
        if flow.output.is_null() {
            return Err(ModuleError::failed("no output"));
        }
        unsafe { self.output.flow().write(flow.output) };
        let slots = unsafe { slice(flow.scratch, self.scratch.len()) };
        for (index, texture) in self.scratch.iter().enumerate() {
            let slot = slots.get(index).copied().unwrap_or(ptr::null_mut());
            if slot.is_null() {
                return Err(ModuleError::failed(format!("no scratch texture {index}")));
            }
            let flow_texture = FlowScratchTexture {
                width: texture.size.width,
                height: texture.size.height,
                format: texture.format.raw(),
                ..FlowScratchTexture::empty()
            };
            unsafe { flow_texture.write(slot) };
        }
        flow.scratch_count = self.scratch.len() as u32;
        // Last, after every check: Flow releases the state only once configure succeeds.
        let room = std::mem::offset_of!(FlowNodeTextures, state_release) + size_of::<usize>();
        if let (true, Some(state)) = (passes_state && flow.size as usize >= room, &self.state) {
            unsafe extern "C" fn release(_ctx: *mut c_void, state: *mut c_void) {
                guard((), || drop(unsafe { Box::from_raw(state.cast::<NodeState>()) }));
            }
            flow.state = Box::into_raw(Box::new(state.clone())).cast();
            flow.state_release = Some(release);
        }
        unsafe { flow.write(textures) };
        Ok(())
    }
}

/// FLOW_RUNTIME_METAL4.
pub(crate) fn metal4_runtime() -> FlowStr {
    FlowStr { data: FLOW_RUNTIME_METAL4.as_ptr(), length: FLOW_RUNTIME_METAL4.count_bytes() as u64 }
}

// MARK: Bridges

// `repr(C)`: `shader` is first whatever `N`, so a node's `ctx` reads as it without knowing `N`.
#[repr(C)]
struct ShaderNodeBridge<N> {
    /// `node`, in the same box.
    shader: *const dyn ShaderNode,
    node: N,
    host: ModuleHost,
    /// Both sides list `Capability::DISPLAY_NODE_STATE`.
    passes_state: bool,
    /// Of the type that made the node; empty for a registered one.
    parameters: Vec<NodeParameter>,
    /// A sampler's: each function `prepare` gave, which Flow may read until `destroy`.
    functions: Mutex<Vec<Metal4SamplerFunction>>,
}

/// The node's FlowDisplayNode, without the `runtime`, `descriptor`, and `runtime_interface` that are read only at
/// registration.
pub(crate) fn display_node_vtable<N: ShaderNode>(
    node: N,
    host: ModuleHost,
    quality_levels: u32,
    passes_state: bool,
    parameters: Vec<NodeParameter>,
) -> FlowDisplayNode {
    unsafe extern "C" fn configure<N: ShaderNode>(
        ctx: *mut c_void,
        input: *const FlowNodeSpec,
        context: FlowStr,
        textures: *mut FlowNodeTextures,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { bridge::<N>(ctx) };
        report(&bridge.host, error, || {
            if input.is_null() || textures.is_null() {
                return Err(ModuleError::failed("no input or textures"));
            }
            let input = NodeSpec::from_flow(unsafe { FlowNodeSpec::read(input) })?;
            let mut context = NodeContext::from_json(unsafe { bytes(context) })?;
            context.arguments = typed_arguments(&bridge.parameters, context.arguments);
            unsafe { bridge.node.configure(&input, &context)?.write(textures, bridge.passes_state) }?;
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn set_quality<N: ShaderNode>(ctx: *mut c_void, level: i32) {
        guard((), || unsafe { bridge::<N>(ctx) }.node.set_quality(level.max(0) as u32));
    }
    let functions = Mutex::default();
    let ctx =
        into_context(ShaderNodeBridge { shader: ptr::null::<N>(), node, host, passes_state, parameters, functions });
    unsafe {
        let bridge = ctx.cast::<ShaderNodeBridge<N>>();
        (*bridge).shader = ptr::addr_of!((*bridge).node);
    }
    FlowDisplayNode {
        ctx,
        configure: Some(configure::<N>),
        set_quality: if quality_levels > 1 { Some(set_quality::<N>) } else { None },
        destroy: Some(drop_context::<ShaderNodeBridge<N>>),
        ..FlowDisplayNode::empty()
    }
}

/// FlowDisplayNode.runtime_interface of `N`'s nodes, which Flow copies at registration.
pub(crate) fn metal4_vtable<N: Metal4ShaderNode>() -> FlowMetal4Node {
    unsafe extern "C" fn prepare<N: Metal4ShaderNode>(
        ctx: *mut c_void,
        device: FlowMTLDevice,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { bridge::<N>(ctx) };
        report(&bridge.host, error, || {
            let device = unsafe { device.cast::<ProtocolObject<dyn MTLDevice>>().as_ref() }
                .ok_or_else(|| ModuleError::failed("no device"))?;
            bridge.node.prepare(device)?;
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn encode<N: Metal4ShaderNode>(
        ctx: *mut c_void,
        encoder: FlowMTL4ComputeCommandEncoder,
        pass: *const FlowMetal4NodePass,
    ) {
        guard((), || {
            let encoder = unsafe { encoder.cast::<ProtocolObject<dyn MTL4ComputeCommandEncoder>>().as_ref() };
            if let (Some(encoder), false) = (encoder, pass.is_null()) {
                let flow = unsafe { FlowMetal4NodePass::read(pass) };
                if let Some(pass) = unsafe { Metal4NodePass::new(&flow) } {
                    unsafe { bridge::<N>(ctx) }.node.encode(encoder, pass);
                }
            }
        });
    }
    unsafe extern "C" fn residency_set<N: Metal4ShaderNode>(ctx: *mut c_void) -> FlowMTLResidencySet {
        guard(ptr::null_mut(), || {
            let set = unsafe { bridge::<N>(ctx) }.node.residency_set();
            set.map_or(ptr::null_mut(), |set| ptr::from_ref(set).cast_mut().cast())
        })
    }
    FlowMetal4Node {
        prepare: Some(prepare::<N>),
        encode: Some(encode::<N>),
        residency_set: Some(residency_set::<N>),
        ..FlowMetal4Node::empty()
    }
}

/// FlowDisplayNode.runtime_interface of `N`'s samplers, which Flow copies at registration.
pub(crate) fn sampler_vtable<N: Metal4SamplerNode>() -> FlowMetal4Sampler {
    unsafe extern "C" fn prepare<N: Metal4SamplerNode>(
        ctx: *mut c_void,
        device: FlowMTLDevice,
        function: *mut FlowMetal4SamplerFunction,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { bridge::<N>(ctx) };
        report(&bridge.host, error, || {
            let device = unsafe { device.cast::<ProtocolObject<dyn MTLDevice>>().as_ref() }
                .ok_or_else(|| ModuleError::failed("no device"))?;
            if function.is_null() {
                return Err(ModuleError::failed("no function"));
            }
            let made = bridge.node.prepare(device)?;
            let mut functions = bridge.functions.lock().unwrap_or_else(PoisonError::into_inner);
            let index = functions.iter().position(|kept| kept.is_same(&made)).unwrap_or_else(|| {
                functions.push(made);
                functions.len() - 1
            });
            let kept = &functions[index];
            let flow = FlowMetal4SamplerFunction {
                library: Retained::as_ptr(&kept.library).cast_mut().cast(),
                name: flow_str(&kept.name),
                constants: kept
                    .constants
                    .as_ref()
                    .map_or(ptr::null_mut(), |constants| Retained::as_ptr(constants).cast_mut().cast()),
                ..unsafe { FlowMetal4SamplerFunction::read(function) }
            };
            unsafe { flow.write(function) };
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn encode<N: Metal4SamplerNode>(
        ctx: *mut c_void,
        uniforms: *mut c_void,
        uniform_length: u32,
        headroom: f64,
        state: *mut c_void,
    ) {
        guard((), || {
            if uniforms.is_null() {
                return;
            }
            let uniforms = unsafe { std::slice::from_raw_parts_mut(uniforms.cast::<u8>(), uniform_length as usize) };
            let state = unsafe { state.cast::<NodeState>().as_ref() }.map(|state| &**state);
            unsafe { bridge::<N>(ctx) }.node.encode(Metal4SamplerPass { headroom, state, uniforms });
        });
    }
    unsafe extern "C" fn residency_set<N: Metal4SamplerNode>(ctx: *mut c_void) -> FlowMTLResidencySet {
        guard(ptr::null_mut(), || {
            let set = unsafe { bridge::<N>(ctx) }.node.residency_set();
            set.map_or(ptr::null_mut(), |set| ptr::from_ref(set).cast_mut().cast())
        })
    }
    FlowMetal4Sampler {
        prepare: Some(prepare::<N>),
        encode: Some(encode::<N>),
        residency_set: Some(residency_set::<N>),
        ..FlowMetal4Sampler::empty()
    }
}

/// # Safety
/// `ctx` is the bridge's.
unsafe fn bridge<'a, N>(ctx: *mut c_void) -> &'a ShaderNodeBridge<N> {
    unsafe { &*ctx.cast::<ShaderNodeBridge<N>>() }
}

/// The node of a FlowDisplayNode's `ctx` that `NodeType::make` returned, whatever its kind.
///
/// # Safety
/// `ctx` is a bridge's, valid for `'a`.
pub(crate) unsafe fn made_node<'a>(ctx: *mut c_void) -> &'a dyn ShaderNode {
    unsafe { &**ctx.cast::<*const dyn ShaderNode>() }
}

/// Passes `node` to Flow through `pass`, `register_display_node` or `FlowNodeSink.add_display_node`, which take its id
/// and copy it; on an error the module keeps it, so it is destroyed here. `parameters` are its type's.
pub(crate) fn pass_display_node<N: Metal4ShaderNode>(
    node: N,
    host: ModuleHost,
    passes_state: bool,
    parameters: Vec<NodeParameter>,
    pass: impl FnOnce(FlowStr, *const FlowDisplayNode, *mut FlowError) -> i32,
) -> Result<(), ModuleError> {
    let metal4 = metal4_vtable::<N>();
    pass_node(node, false, ptr::from_ref(&metal4).cast(), host, passes_state, parameters, pass)
}

/// As `pass_display_node`, for a sampler.
pub(crate) fn pass_sampler_node<N: Metal4SamplerNode>(
    node: N,
    host: ModuleHost,
    passes_state: bool,
    parameters: Vec<NodeParameter>,
    pass: impl FnOnce(FlowStr, *const FlowDisplayNode, *mut FlowError) -> i32,
) -> Result<(), ModuleError> {
    let sampler = sampler_vtable::<N>();
    pass_node(node, true, ptr::from_ref(&sampler).cast(), host, passes_state, parameters, pass)
}

/// `node` with `interface`, its runtime interface, valid during the call.
fn pass_node<N: ShaderNode>(
    node: N,
    is_sampler: bool,
    interface: *const c_void,
    host: ModuleHost,
    passes_state: bool,
    parameters: Vec<NodeParameter>,
    pass: impl FnOnce(FlowStr, *const FlowDisplayNode, *mut FlowError) -> i32,
) -> Result<(), ModuleError> {
    let descriptor = node.descriptor();
    let json = descriptor
        .abi_json(is_sampler)
        .ok_or_else(|| ModuleError::failed(format!("Flow runs no nodes at the hook of {}", descriptor.id)))?;
    let vtable = FlowDisplayNode {
        runtime: metal4_runtime(),
        descriptor: flow_str(&json),
        runtime_interface: interface,
        ..display_node_vtable(node, host, descriptor.quality_levels, passes_state, parameters)
    };
    let result = host.check(|error| pass(flow_str(&descriptor.id), &vtable, error));
    if result.is_err() {
        vtable.destroy();
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::abi::flow_str;
    use crate::testing::tests::module_host;
    use std::panic::{AssertUnwindSafe, catch_unwind};
    use std::sync::Mutex;

    /// What `encode` saw, textures as addresses.
    #[derive(Debug, PartialEq)]
    struct SeenPass {
        input: (usize, [f64; 2], f32),
        bindings: Vec<(usize, [f64; 2], f32)>,
        scratch: Vec<usize>,
        output: usize,
        uniforms: Vec<u8>,
        uniform_address: u64,
        headroom: f64,
        state: Option<i32>,
    }

    static SEEN_PASS: Mutex<Option<SeenPass>> = Mutex::new(None);

    fn address<T: ?Sized>(object: &T) -> usize {
        ptr::from_ref(object).cast::<u8>() as usize
    }

    /// Records each pass with its frame info at 0 and a `u32` 7 after it; configures twice its input's width, with its
    /// input's width as the state.
    struct Recorder;

    impl ShaderNode for Recorder {
        fn descriptor(&self) -> NodeDescriptor {
            NodeDescriptor::new("com.example.test.recorder", Hook::Main)
        }

        fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
            let output = NodeSpec { size: PixelSize { width: input.size.width * 2, ..input.size }, ..*input };
            Ok(NodeTextures { state: Some(Arc::new(input.size.width)), ..NodeTextures::new(output) })
        }
    }

    impl Metal4ShaderNode for Recorder {
        fn prepare(&self, _device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
            Ok(())
        }

        fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, mut pass: Metal4NodePass<'_>) {
            let texture =
                |texture: Metal4NodeTexture<'_>| (address(texture.texture), texture.offset, texture.multiplier);
            pass.store_frame_info(0);
            pass.store_uniform(Metal4NodePass::FRAME_INFO_LENGTH, &7u32);
            *SEEN_PASS.lock().unwrap() = Some(SeenPass {
                input: texture(pass.input),
                bindings: pass.bindings.iter().map(texture).collect(),
                scratch: pass.scratch.iter().map(|texture| address(*texture)).collect(),
                output: address(pass.output),
                uniforms: pass.uniforms[..Metal4NodePass::FRAME_INFO_LENGTH + 4].to_vec(),
                uniform_address: pass.uniform_address,
                headroom: pass.headroom,
                state: pass.state::<i32>().copied(),
            });
        }
    }

    #[test]
    fn descriptors_cross_as_json() {
        let probe = NodeDescriptor {
            reads_input: false,
            color_space: Some(NodeColorSpace::LinearRgb),
            quality_levels: 2,
            properties: vec!["com.example.strength".into()],
            bindings: vec!["MAIN".into(), "NATIVE".into()],
            saved_texture: Some("PROBE".into()),
            ..NodeDescriptor::new("com.example.test.probe", Hook::PlaneScaled(VideoPlane::Chroma))
        };
        let json = concat!(
            r#"{"bindings":["MAIN","NATIVE"],"colorSpace":"linearRGB","hook":"plane-scaled(chroma)","#,
            r#""isPointwise":false,"isSampler":false,"properties":["com.example.strength"],"qualityLevels":2,"#,
            r#""readsInput":false,"savedTexture":"PROBE"}"#
        );
        assert_eq!(probe.abi_json(false).as_deref(), Some(json));
        let plain = NodeDescriptor::new("com.example.test.plain", Hook::Main);
        let json = concat!(
            r#"{"bindings":[],"hook":"main","isPointwise":false,"isSampler":true,"properties":[],"qualityLevels":1,"#,
            r#""readsInput":true}"#
        );
        assert_eq!(plain.abi_json(true).as_deref(), Some(json));
        assert_eq!(NodeDescriptor::new("n", Hook::PlaneScaled(VideoPlane::Luma)).abi_json(false), None);
    }

    /// Flow's FlowNodeTextures with room for `capacity` scratch textures; its state and `state_release`.
    fn configure(
        node: &FlowDisplayNode,
        input: FlowNodeSpec,
        context: &str,
        capacity: usize,
    ) -> Result<(*mut c_void, Option<unsafe extern "C" fn(*mut c_void, *mut c_void)>), ModuleError> {
        let mut output = FlowNodeSpec::empty();
        let mut scratch = vec![FlowScratchTexture::empty(); capacity];
        let slots: Vec<*mut FlowScratchTexture> = scratch.iter_mut().map(ptr::from_mut).collect();
        let mut textures = FlowNodeTextures {
            output: &mut output,
            scratch: slots.as_ptr(),
            scratch_capacity: capacity as u32,
            ..FlowNodeTextures::empty()
        };
        let host = module_host();
        host.check(|error| unsafe {
            node.configure.unwrap()(node.ctx, &input, flow_str(context), &mut textures, error)
        })?;
        Ok((textures.state, textures.state_release))
    }

    #[test]
    fn configure_refuses_what_flow_would_not_pass() {
        let node = display_node_vtable(Recorder, module_host(), 1, false, Vec::new());
        let input =
            FlowNodeSpec { width: 640, height: 360, pixel_format: FLOW_TEXTURE_FORMAT_RG32F, ..FlowNodeSpec::empty() };
        let scaled =
            r#"{"hook": "scaled", "nativeSize": {"width": 1, "height": 1}, "scaledSize": {"width": 1, "height": 1}"#;
        assert_eq!(configure(&node, input, &format!("{scaled}}}"), 0), Ok((ptr::null_mut(), None)));
        let failures = [
            (input, r#"{"hook": "nowhere"}"#.to_owned(), "context: hook"),
            (input, format!(r#"{scaled}, "sourcePeak": "high"}}"#), "context: sourcePeak is not a number"),
            (input, format!(r#"{scaled}, "bindings": {{"MAIN": {{}}}}}}"#), "context: binding MAIN"),
            (input, "[]".to_owned(), "context: not a JSON object"),
            (FlowNodeSpec { pixel_format: 9, ..input }, format!("{scaled}}}"), "pixel format 9"),
            (FlowNodeSpec { width: 0, ..input }, format!("{scaled}}}"), "size 0 × 360"),
        ];
        for (input, context, message) in failures {
            assert_eq!(configure(&node, input, &context, 0), Err(ModuleError::failed(message)));
        }
        unsafe { node.destroy.unwrap()(node.ctx) };
    }

    /// With both sides listing `DISPLAY_NODE_STATE`, configure passes its state, which `state_release` drops.
    #[test]
    fn configure_passes_the_state() {
        let node = display_node_vtable(Recorder, module_host(), 1, true, Vec::new());
        let input = FlowNodeSpec {
            width: 640,
            height: 360,
            pixel_format: FLOW_TEXTURE_FORMAT_RGBA16F,
            ..FlowNodeSpec::empty()
        };
        let context =
            r#"{"hook": "main", "nativeSize": {"width": 1, "height": 1}, "scaledSize": {"width": 1, "height": 1}}"#;
        let (state, release) = configure(&node, input, context, 0).unwrap();
        let held = unsafe { &*state.cast::<NodeState>() };
        assert_eq!(held.downcast_ref::<i32>(), Some(&640));
        let weak = Arc::downgrade(held);
        unsafe { release.unwrap()(node.ctx, state) };
        assert!(weak.upgrade().is_none());
        unsafe { node.destroy.unwrap()(node.ctx) };
    }

    /// Records the arguments of each `configure`'s context.
    struct ArgumentsRecorder(Arc<Mutex<Option<BTreeMap<String, PropertyValue>>>>);

    impl ShaderNode for ArgumentsRecorder {
        fn descriptor(&self) -> NodeDescriptor {
            NodeDescriptor::new("com.example.test.arguments", Hook::Main)
        }

        fn configure(&self, input: &NodeSpec, context: &NodeContext) -> Result<NodeTextures, ModuleError> {
            *self.0.lock().unwrap() = Some(context.arguments.clone());
            Ok(NodeTextures::new(*input))
        }
    }

    impl Metal4ShaderNode for ArgumentsRecorder {
        fn prepare(&self, _device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
            Ok(())
        }

        fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, _pass: Metal4NodePass<'_>) {}
    }

    /// Flow writes 2.0 as 2: the context's value of its type's `number` parameter reads as a `Double` all the same.
    #[test]
    fn configure_reads_arguments_by_the_parameters_of_its_type() {
        let seen = Arc::default();
        let gain = NodeParameter {
            name: "gain".into(),
            title: "Gain".into(),
            kind: crate::NodeParameterKind::Number { range: 0.0..=3.0, integer: false },
            default: PropertyValue::Double(1.0),
        };
        let node = display_node_vtable(ArgumentsRecorder(Arc::clone(&seen)), module_host(), 1, false, vec![gain]);
        let input = FlowNodeSpec {
            width: 640,
            height: 360,
            pixel_format: FLOW_TEXTURE_FORMAT_RGBA16F,
            ..FlowNodeSpec::empty()
        };
        let context = r#"{"hook": "main", "nativeSize": {"width": 1, "height": 1}, "scaledSize": {"width": 1, "height": 1}, "arguments": {"gain": 2, "other": 2}}"#;
        configure(&node, input, context, 0).unwrap();
        let expected =
            BTreeMap::from([("gain".into(), PropertyValue::Double(2.0)), ("other".into(), PropertyValue::Int(2))]);
        assert_eq!(*seen.lock().unwrap(), Some(expected));
        unsafe { node.destroy.unwrap()(node.ctx) };
    }

    #[test]
    fn encode_reads_the_pass_and_skips_one_missing_a_texture() {
        let node = display_node_vtable(Recorder, module_host(), 1, true, Vec::new());
        let metal4 = metal4_vtable::<Recorder>();
        // Stand-ins for Metal objects: the node only takes their addresses.
        let objects = [0u64; 6];
        let object = |index: usize| ptr::from_ref(&objects[index]).cast_mut().cast::<c_void>();
        let binding = |index, offset_y, multiplier| FlowMetal4NodeTexture {
            texture: object(index),
            offset_y,
            multiplier,
            ..FlowMetal4NodeTexture::empty()
        };
        let bindings = [binding(1, 0.0, 1.0), binding(2, 0.5, 1.5)];
        let binding_list: Vec<*const FlowMetal4NodeTexture> = bindings.iter().map(ptr::from_ref).collect();
        let scratch = [object(3), object(4)];
        let mut uniforms = [0xffu8; 256];
        let frame_info: Vec<u8> = (1..=40).collect();
        let mut state: NodeState = Arc::new(320i32);
        let pass = FlowMetal4NodePass {
            input: object(0),
            input_offset_x: 0.25,
            input_multiplier: 2.0,
            bindings: binding_list.as_ptr(),
            binding_count: 2,
            output: object(5),
            uniforms: uniforms.as_mut_ptr().cast(),
            uniform_address: 0x1000,
            uniform_length: 256,
            headroom: 4.0,
            frame_info: frame_info.as_ptr().cast(),
            frame_info_length: 40,
            scratch: scratch.as_ptr(),
            scratch_count: 2,
            state: ptr::from_mut(&mut state).cast(),
            ..FlowMetal4NodePass::empty()
        };
        let encoder = object(0);
        unsafe { metal4.encode.unwrap()(node.ctx, encoder, &pass) };
        // Flow's 40 bytes, zero to the SDK's 48, then the u32.
        let mut stored = frame_info.clone();
        stored.resize(Metal4NodePass::FRAME_INFO_LENGTH, 0);
        stored.extend(7u32.to_ne_bytes());
        let at = |index| object(index) as usize;
        let seen = SeenPass {
            input: (at(0), [0.25, 0.0], 2.0),
            bindings: vec![(at(1), [0.0, 0.0], 1.0), (at(2), [0.0, 0.5], 1.5)],
            scratch: vec![at(3), at(4)],
            output: at(5),
            uniforms: stored,
            uniform_address: 0x1000,
            headroom: 4.0,
            state: Some(320),
        };
        assert_eq!(SEEN_PASS.lock().unwrap().take(), Some(seen));

        let missing = [object(3), ptr::null_mut()];
        unsafe { metal4.encode.unwrap()(node.ctx, encoder, &FlowMetal4NodePass { scratch: missing.as_ptr(), ..pass }) };
        let unbound = [binding(1, 0.0, 1.0), FlowMetal4NodeTexture { texture: ptr::null_mut(), ..bindings[1] }];
        let unbound_list: Vec<*const FlowMetal4NodeTexture> = unbound.iter().map(ptr::from_ref).collect();
        let pass_unbound = FlowMetal4NodePass { bindings: unbound_list.as_ptr(), ..pass };
        unsafe { metal4.encode.unwrap()(node.ctx, encoder, &pass_unbound) };
        unsafe { metal4.encode.unwrap()(node.ctx, encoder, &FlowMetal4NodePass { output: ptr::null_mut(), ..pass }) };
        assert!(SEEN_PASS.lock().unwrap().is_none());
        unsafe { node.destroy.unwrap()(node.ctx) };
    }

    /// FRAME_INFO_LENGTH against FlowFrameInfo in the layout snapshot.
    #[test]
    fn frame_info_length_is_the_shader_abis() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../flow-module-sdk-sys/tests/layout.json");
        let snapshot: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        let size = snapshot["structs"]["FlowFrameInfo"]["size"].as_u64();
        assert_eq!(size, Some(Metal4NodePass::FRAME_INFO_LENGTH as u64));
    }

    #[test]
    fn uniforms_stay_in_range_and_aligned() {
        let objects = [0u64; 2];
        let object = |index: usize| ptr::from_ref(&objects[index]).cast_mut().cast::<c_void>();
        let mut uniforms = [0xffu8; 64];
        let flow = FlowMetal4NodePass {
            input: object(0),
            output: object(1),
            uniforms: uniforms.as_mut_ptr().cast(),
            uniform_length: 64,
            ..FlowMetal4NodePass::empty()
        };
        let mut pass = unsafe { Metal4NodePass::new(&flow) }.unwrap();
        pass.store_frame_info(16);
        pass.store_uniform(60, &1u32);
        // Past the end, unaligned, unaligned for FlowFrameInfo, past the end, overflowing.
        for (offset, frame_info) in [(62, false), (2, false), (8, true), (32, true), (usize::MAX, false)] {
            let stored = catch_unwind(AssertUnwindSafe(|| {
                if frame_info { pass.store_frame_info(offset) } else { pass.store_uniform(offset, &1u32) }
            }));
            assert!(stored.is_err(), "{offset}");
        }
        assert!(uniforms[..16].iter().all(|byte| *byte == 0xff) && uniforms[16..60].iter().all(|byte| *byte == 0));
        assert_eq!(&uniforms[60..], &1u32.to_ne_bytes());
    }
}
