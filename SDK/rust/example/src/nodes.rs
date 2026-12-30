//! The nodes of SDK/conformance/SPEC.md, as SDKNodes.swift implements them for the Swift SDK.

use crate::{count, id, store, store_text};
use flow_module_sdk::objc2::Message;
use flow_module_sdk::objc2::runtime::ProtocolObject;
use flow_module_sdk::objc2_metal::{
    MTL4ComputeCommandEncoder, MTLBuffer, MTLDevice, MTLLibrary, MTLResidencySet, MTLResidencySetDescriptor,
    MTLResourceOptions, MTLTexture,
};
use flow_module_sdk::*;
use std::sync::atomic::{AtomicI64, Ordering};

unsafe extern "C" {
    fn pthread_main_np() -> i32;
}

/// What probe's and frame-blend's `encode` records: fixed slots, as the counters' map allocates; `RECORDED` holds them in this order.
#[derive(Clone, Copy)]
enum Recorded {
    Encode,
    Textures,
    Bindings,
    BindingOffsetY,
    BindingMultiplier,
    InputOffsetX,
    InputMultiplier,
    Uniforms,
    Headroom,
    FrameInfoLength,
    Frame,
    Scratch,
    FrameBlendWindow,
    FrameBlendPosition,
    FrameBlendIndexStep,
}

pub(crate) static RECORDED: [(&str, AtomicI64); 15] = [
    ("probe_encode", AtomicI64::new(0)),
    ("probe_textures", AtomicI64::new(0)),
    ("probe_bindings", AtomicI64::new(0)),
    ("probe_binding_offset_y", AtomicI64::new(0)),
    ("probe_binding_multiplier", AtomicI64::new(0)),
    ("probe_input_offset_x", AtomicI64::new(0)),
    ("probe_input_multiplier", AtomicI64::new(0)),
    ("probe_uniforms", AtomicI64::new(0)),
    ("probe_headroom", AtomicI64::new(0)),
    ("probe_frame_info_length", AtomicI64::new(0)),
    ("probe_frame", AtomicI64::new(0)),
    ("probe_scratch", AtomicI64::new(0)),
    ("frame_blend_window", AtomicI64::new(0)),
    ("frame_blend_position", AtomicI64::new(0)),
    ("frame_blend_index_step", AtomicI64::new(0)),
];

fn record(slot: Recorded, value: i64) {
    RECORDED[slot as usize].1.store(value, Ordering::Relaxed);
}

/// `value` × 1000, rounded.
fn thousandths(value: f64) -> i64 {
    (value * 1000.0).round() as i64
}

/// Counts its drop in "node_destroy", and in "node_destroy_off_main" off the main thread.
fn count_drop() {
    count("node_destroy");
    if unsafe { pthread_main_np() } == 0 {
        count("node_destroy_off_main");
    }
}

// MARK: invert

pub(crate) struct InvertNode {
    id: String,
    host: ModuleHost,
    kernel: Metal4ComputeKernel,
}

impl InvertNode {
    pub(crate) fn new(host: ModuleHost, id: String) -> Self {
        Self { id, host, kernel: Metal4ComputeKernel::new("flow_invert", 2, 0) }
    }
}

impl Drop for InvertNode {
    fn drop(&mut self) {
        count_drop();
    }
}

impl ShaderNode for InvertNode {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor { is_pointwise: true, ..NodeDescriptor::new(self.id.clone(), Hook::Main) }
    }

    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        let library = self.host.resources_directory().ok().map(|directory| directory.join("Invert.metallib"));
        library.filter(|library| library.exists()).ok_or_else(|| ModuleError::failed("no Invert.metallib"))?;
        Ok((*input).into())
    }
}

impl Metal4ShaderNode for InvertNode {
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        count("invert_prepare");
        self.kernel.prepare(device, || self.host.make_shader_library(device, Some("Invert")))
    }

    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4NodePass<'_>) {
        count("invert_encode");
        self.kernel.dispatch(encoder, pass.output, |table| {
            table.set_texture(pass.input.texture, 0);
            table.set_texture(pass.output, 1);
        });
    }
}

// MARK: sampler

/// Draws as invert in a pass of Flow's, subtracting from the white its `encode` writes.
pub(crate) struct SamplerNode {
    host: ModuleHost,
    library: Metal4NodeObject<dyn MTLLibrary>,
}

impl SamplerNode {
    pub(crate) fn new(host: ModuleHost) -> Self {
        Self { host, library: Metal4NodeObject::new() }
    }
}

impl Drop for SamplerNode {
    fn drop(&mut self) {
        count_drop();
    }
}

impl ShaderNode for SamplerNode {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor::new(id("sampler"), Hook::Scaled)
    }

    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        let library = self.host.resources_directory().ok().map(|directory| directory.join("Invert.metallib"));
        library.filter(|library| library.exists()).ok_or_else(|| ModuleError::failed("no Invert.metallib"))?;
        Ok((*input).into())
    }
}

impl Metal4SamplerNode for SamplerNode {
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<Metal4SamplerFunction, ModuleError> {
        count("sampler_prepare");
        let library = self.library.prepare(device, || self.host.make_shader_library(device, Some("Invert")))?;
        Ok(Metal4SamplerFunction { library: library.retain(), name: "flow_invert_sample".into(), constants: None })
    }

    fn encode(&self, mut pass: Metal4SamplerPass<'_>) {
        count("sampler_encode");
        pass.store_uniform(0, &[1.0f32; 4]);
    }
}

// MARK: inversion

/// Makes `passes` nodes that draw as invert; counts its drop in "inversion_destroy".
pub(crate) struct InversionType {
    pub(crate) host: ModuleHost,
}

impl Drop for InversionType {
    fn drop(&mut self) {
        count("inversion_destroy");
    }
}

/// `passes` of an entry's arguments; 0 if missing.
fn passes(arguments: &NodeArguments) -> usize {
    arguments.get("passes").and_then(PropertyValue::as_f64).unwrap_or(0.0) as usize
}

impl NodeType for InversionType {
    fn id(&self) -> &str {
        "com.example.rust.inversion"
    }

    fn title(&self) -> &str {
        "Inversion"
    }

    fn parameters(&self) -> Vec<NodeParameter> {
        vec![
            NodeParameter {
                name: "passes".into(),
                title: "Passes".into(),
                kind: NodeParameterKind::Number { range: 1.0..=3.0, integer: true },
                default: PropertyValue::Int(1),
            },
            NodeParameter {
                name: "label".into(),
                title: "Label".into(),
                kind: NodeParameterKind::Choice(vec!["a".into(), "b".into()]),
                default: PropertyValue::String("a".into()),
            },
        ]
    }

    fn make(&self, arguments: &NodeArguments) -> Result<Vec<EntryNode>, ModuleError> {
        count("inversion_make");
        let passes = passes(arguments);
        store("inversion_passes", passes as i64);
        Ok((0..passes).map(|_| EntryNode::shader(InvertNode::new(self.host, id("inversion")))).collect())
    }

    fn update(&self, nodes: &[&dyn ShaderNode], arguments: &NodeArguments) -> bool {
        count("inversion_update");
        nodes.len() == passes(arguments)
    }
}

// MARK: frame-inversion

/// flow_invert on each plane of a frame.
pub(crate) struct FrameInvertNode {
    host: ModuleHost,
    kernel: Metal4ComputeKernel,
}

impl Drop for FrameInvertNode {
    fn drop(&mut self) {
        count_drop();
    }
}

impl FilterNode for FrameInvertNode {
    fn id(&self) -> &str {
        "com.example.rust.frame-invert"
    }
}

impl Metal4FilterNode for FrameInvertNode {
    fn pixel_formats(&self) -> Vec<VideoPixelFormat> {
        vec![VideoPixelFormat::NV12, VideoPixelFormat::P010]
    }

    fn prepare(&self, input: &StreamSpec, device: &ProtocolObject<dyn MTLDevice>) -> Result<StreamSpec, ModuleError> {
        count("frame_invert_prepare");
        self.kernel.prepare(device, || self.host.make_shader_library(device, Some("Invert")))?;
        Ok(*input)
    }

    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4FramePass<'_>) {
        count("frame_invert_encode");
        for (input, output) in pass.input.iter().zip(pass.output) {
            self.kernel.dispatch(encoder, output, |table| {
                table.set_texture(input, 0);
                table.set_texture(output, 1);
            });
        }
    }
}

/// Makes one frame-invert; counts its drop in "frame_inversion_destroy".
pub(crate) struct FrameInversionType {
    pub(crate) host: ModuleHost,
}

impl Drop for FrameInversionType {
    fn drop(&mut self) {
        count("frame_inversion_destroy");
    }
}

impl NodeType for FrameInversionType {
    fn id(&self) -> &str {
        "com.example.rust.frame-inversion"
    }

    fn title(&self) -> &str {
        "Frame Inversion"
    }

    fn graph(&self) -> NodeGraph {
        NodeGraph::Frame
    }

    fn parameters(&self) -> Vec<NodeParameter> {
        Vec::new()
    }

    fn make(&self, _arguments: &NodeArguments) -> Result<Vec<EntryNode>, ModuleError> {
        count("frame_inversion_make");
        let kernel = Metal4ComputeKernel::new("flow_invert", 2, 0);
        Ok(vec![EntryNode::filter(FrameInvertNode { host: self.host, kernel })])
    }
}

// MARK: frame-blend

/// An interpolator to twice the frame rate: mixes the current frame and the next by `position`.
pub(crate) struct FrameBlendNode {
    host: ModuleHost,
    kernel: Metal4ComputeKernel,
    /// flow_blend's position, which `encode` writes: the GPU has finished the frame before.
    position: Metal4NodeObject<dyn MTLBuffer>,
    residency: Metal4NodeObject<dyn MTLResidencySet>,
}

impl Drop for FrameBlendNode {
    fn drop(&mut self) {
        count_drop();
    }
}

impl FilterNode for FrameBlendNode {
    fn id(&self) -> &str {
        "com.example.rust.frame-blend"
    }
}

impl Metal4FilterNode for FrameBlendNode {
    fn pixel_formats(&self) -> Vec<VideoPixelFormat> {
        vec![VideoPixelFormat::NV12, VideoPixelFormat::P010]
    }

    fn window(&self) -> FrameWindow {
        FrameWindow::new(0, 1)
    }

    fn passes_input_frames(&self) -> bool {
        true
    }

    fn prepare(&self, input: &StreamSpec, device: &ProtocolObject<dyn MTLDevice>) -> Result<StreamSpec, ModuleError> {
        count("frame_blend_prepare");
        let rate = input.frame_rate.ok_or_else(|| ModuleError::failed("unknown frame rate"))?;
        self.kernel.prepare(device, || self.host.make_shader_library(device, Some("Invert")))?;
        let position = self.position.prepare(device, || {
            device
                .newBufferWithLength_options(size_of::<f32>(), MTLResourceOptions::StorageModeShared)
                .ok_or_else(|| ModuleError::failed("cannot make a buffer"))
        })?;
        self.residency.prepare(device, || {
            let set = device.newResidencySetWithDescriptor_error(&MTLResidencySetDescriptor::new())?;
            set.addAllocation(position.as_ref());
            set.commit();
            Ok(set)
        })?;
        Ok(StreamSpec { frame_rate: Some(Rational::new(rate.numerator * 2, rate.denominator)), ..*input })
    }

    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4FramePass<'_>) {
        let Some(position) = self.position.get() else { return };
        let (current, next) = (pass.frame(0), pass.frame(1));
        count("frame_blend_encode");
        let FrameWindow { before, after } = self.window();
        record(Recorded::FrameBlendWindow, i64::from(before + 1 + after));
        record(Recorded::FrameBlendPosition, thousandths(pass.position));
        record(Recorded::FrameBlendIndexStep, (next.index - current.index) as i64);
        // Shared memory of one float, which only this call uses now.
        unsafe { position.contents().cast::<f32>().write(pass.position as f32) };
        for (plane, output) in pass.output.iter().enumerate() {
            self.kernel.dispatch(encoder, output, |table| {
                table.set_texture(current.planes[plane], 0);
                table.set_texture(next.planes[plane], 1);
                table.set_texture(output, 2);
                table.set_address(position.gpuAddress(), 0);
            });
        }
    }

    fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        self.residency.get()
    }
}

/// Makes one frame-blend; counts its drop in "frame_blend_destroy".
pub(crate) struct FrameBlendType {
    pub(crate) host: ModuleHost,
}

impl Drop for FrameBlendType {
    fn drop(&mut self) {
        count("frame_blend_destroy");
    }
}

impl NodeType for FrameBlendType {
    fn id(&self) -> &str {
        "com.example.rust.frame-blend"
    }

    fn title(&self) -> &str {
        "Frame Blend"
    }

    fn graph(&self) -> NodeGraph {
        NodeGraph::Frame
    }

    fn parameters(&self) -> Vec<NodeParameter> {
        Vec::new()
    }

    fn make(&self, _arguments: &NodeArguments) -> Result<Vec<EntryNode>, ModuleError> {
        count("frame_blend_make");
        Ok(vec![EntryNode::filter(FrameBlendNode {
            host: self.host,
            kernel: Metal4ComputeKernel::new("flow_blend", 3, 1),
            position: Metal4NodeObject::new(),
            residency: Metal4NodeObject::new(),
        })])
    }
}

// MARK: probe

/// Records what Flow passes; `encode` must not allocate, as on the Render thread. Fractions are stored × 1000.
pub(crate) struct ProbeNode {
    id: String,
    residency: Metal4NodeObject<dyn MTLResidencySet>,
}

impl ProbeNode {
    pub(crate) fn new(id: String) -> Self {
        Self { id, residency: Metal4NodeObject::new() }
    }
}

impl Drop for ProbeNode {
    fn drop(&mut self) {
        count_drop();
    }
}

/// `name` with its first letter lowercased, as Swift names the cases SDKNodes.swift prints.
fn swift_case(name: String) -> String {
    let mut characters = name.chars();
    characters.next().map_or_else(String::new, |first| first.to_lowercase().chain(characters).collect())
}

/// FLOW_TEXTURE_FORMAT_* of flow_module.h.
fn code(format: TextureFormat) -> i64 {
    use flow_module_sdk::sys::*;
    match format {
        TextureFormat::R16Float => FLOW_TEXTURE_FORMAT_R16F.into(),
        TextureFormat::Rg16Float => FLOW_TEXTURE_FORMAT_RG16F.into(),
        TextureFormat::Rgba16Float => FLOW_TEXTURE_FORMAT_RGBA16F.into(),
        TextureFormat::R32Float => FLOW_TEXTURE_FORMAT_R32F.into(),
        TextureFormat::Rg32Float => FLOW_TEXTURE_FORMAT_RG32F.into(),
        TextureFormat::Rgba32Float => FLOW_TEXTURE_FORMAT_RGBA32F.into(),
    }
}

fn describe_spec(spec: &NodeSpec) -> String {
    let format = swift_case(format!("{:?}", spec.pixel_format));
    format!("{}x{} {format} {:?},{:?}", spec.size.width, spec.size.height, spec.offset[0], spec.offset[1])
}

/// `value` as SDKNodes.swift prints it, keys sorted.
fn describe(value: &PropertyValue) -> String {
    match value {
        PropertyValue::Null => "null".into(),
        PropertyValue::Bool(value) => format!("bool({value})"),
        PropertyValue::Int(value) => format!("int({value})"),
        PropertyValue::Double(value) => format!("double({value:?})"),
        PropertyValue::String(value) => format!("string({value:?})"),
        PropertyValue::Array(values) => format!("[{}]", values.iter().map(describe).collect::<Vec<_>>().join(",")),
        PropertyValue::Object(values) => {
            let fields: Vec<String> = values.iter().map(|(key, value)| format!("{key}:{}", describe(value))).collect();
            format!("{{{}}}", fields.join(","))
        }
    }
}

fn describe_peak(peak: Option<f64>) -> String {
    peak.map_or_else(|| "none".into(), |peak| format!("{peak:?}"))
}

impl ShaderNode for ProbeNode {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor {
            reads_input: false,
            color_space: Some(NodeColorSpace::LinearRgb),
            quality_levels: 2,
            properties: vec!["com.example.strength".into()],
            bindings: vec!["MAIN".into(), "NATIVE".into()],
            saved_texture: Some("PROBE".into()),
            ..NodeDescriptor::new(self.id.clone(), Hook::Scaled)
        }
    }

    fn configure(&self, input: &NodeSpec, context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        count("probe_configure");
        store("probe_spec_width", input.size.width.into());
        store("probe_spec_height", input.size.height.into());
        store("probe_spec_format", code(input.pixel_format));
        store("probe_spec_offset_y", thousandths(input.offset[1]));
        let properties: Vec<String> =
            context.properties.iter().map(|(name, value)| format!("{name}={}", describe(value))).collect();
        store_text(
            "probe_context",
            &[
                format!("input {}", describe_spec(input)),
                format!(
                    "hook {} source {}x{} scaled {}x{}",
                    swift_case(format!("{:?}", context.hook)),
                    context.native_size.width,
                    context.native_size.height,
                    context.scaled_size.width,
                    context.scaled_size.height
                ),
                format!("properties {}", properties.join(" ")),
                format!("peaks {} {}", describe_peak(context.source_peak), describe_peak(context.target_peak)),
                format!("MAIN {}", context.bindings.get("MAIN").map_or_else(|| "none".into(), describe_spec)),
            ]
            .join("; "),
        );
        let size = input.size;
        Ok(NodeTextures {
            output: NodeSpec {
                size: PixelSize { width: size.width * 2, height: size.height },
                pixel_format: TextureFormat::Rgba16Float,
                offset: [0.25, -0.5],
            },
            scratch: vec![
                ScratchTexture {
                    size: PixelSize { width: size.width / 4, height: size.height / 4 },
                    format: TextureFormat::R16Float,
                },
                ScratchTexture { size, format: TextureFormat::Rgba32Float },
            ],
            state: None,
        })
    }

    fn set_quality(&self, level: u32) {
        store("probe_quality", level.into());
    }
}

impl Metal4ShaderNode for ProbeNode {
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        count("probe_prepare");
        self.residency
            .prepare(device, || Ok(device.newResidencySetWithDescriptor_error(&MTLResidencySetDescriptor::new())?))?;
        Ok(())
    }

    fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, mut pass: Metal4NodePass<'_>) {
        RECORDED[Recorded::Encode as usize].1.fetch_add(1, Ordering::Relaxed);
        // The SDK passes no missing texture.
        record(Recorded::Textures, 1);
        record(Recorded::Bindings, pass.bindings.len() as i64);
        let last_width = pass.scratch.last().map_or(0, |texture| texture.width() as i64);
        record(Recorded::Scratch, pass.scratch.len() as i64 * 1000 + last_width);
        if let Some(binding) = pass.bindings.get(1) {
            record(Recorded::BindingOffsetY, thousandths(binding.offset[1]));
            record(Recorded::BindingMultiplier, thousandths(binding.multiplier.into()));
        }
        record(Recorded::InputOffsetX, thousandths(pass.input.offset[0]));
        record(Recorded::InputMultiplier, thousandths(pass.input.multiplier.into()));
        record(Recorded::Uniforms, pass.uniform_length() as i64);
        record(Recorded::Headroom, thousandths(pass.headroom));
        record(Recorded::FrameInfoLength, Metal4NodePass::FRAME_INFO_LENGTH as i64);
        pass.store_frame_info(0);
        // Unread: puts `store_uniform` under the allocation count.
        pass.store_uniform(Metal4NodePass::FRAME_INFO_LENGTH, &1u32);
        // FlowFrameInfo.frame, after the float4 size and float2 textureOffset.
        // Initialized: Flow's memory, FlowFrameInfo, and a u32.
        let uniforms = unsafe { pass.uniforms() };
        let frame = uniforms.get(24..28).and_then(|bytes| bytes.try_into().ok()).unwrap_or_default();
        record(Recorded::Frame, u32::from_ne_bytes(frame).into());
    }

    fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        self.residency.get()
    }
}

// MARK: broken

pub(crate) struct BrokenNode;

impl Drop for BrokenNode {
    fn drop(&mut self) {
        count_drop();
    }
}

impl ShaderNode for BrokenNode {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor::new(id("broken"), Hook::Main)
    }

    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        Ok((*input).into())
    }
}

impl Metal4ShaderNode for BrokenNode {
    fn prepare(&self, _device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        count("broken_prepare");
        Err(ModuleError::failed("broken on purpose"))
    }

    fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, _pass: Metal4NodePass<'_>) {}
}
