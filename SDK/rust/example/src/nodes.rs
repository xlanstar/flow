//! The nodes of SDK/conformance/SPEC.md, as SDKNodes.swift implements them for the Swift SDK.

use crate::{count, id, store, store_text};
use flow_module_sdk::objc2::rc::Retained;
use flow_module_sdk::objc2::runtime::ProtocolObject;
use flow_module_sdk::*;
use objc2_foundation::{NSString, NSURL};
use objc2_metal::{
    MTL4ArgumentTable, MTL4ArgumentTableDescriptor, MTL4ComputeCommandEncoder, MTLComputePipelineState, MTLDevice,
    MTLLibrary, MTLResidencySet, MTLResidencySetDescriptor, MTLSize, MTLTexture,
};
use std::path::PathBuf;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicI64, Ordering};

unsafe extern "C" {
    fn pthread_main_np() -> i32;
}

/// What probe's `encode` records: fixed slots, as the counters' map allocates; `RECORDED` holds them in this order.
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
}

pub(crate) static RECORDED: [(&str, AtomicI64); 12] = [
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

/// What `prepare` made, kept for the first device; Metal objects may be used on any thread.
struct Prepared<T>(OnceLock<(u64, T)>);

unsafe impl<T> Send for Prepared<T> {}
unsafe impl<T> Sync for Prepared<T> {}

impl<T> Prepared<T> {
    const fn new() -> Self {
        Self(OnceLock::new())
    }

    fn value(&self) -> Option<&T> {
        self.0.get().map(|(_, value)| value)
    }

    /// Keeps the first value `make` returns; refuses another device afterwards.
    fn make(
        &self,
        device: &ProtocolObject<dyn MTLDevice>,
        make: impl FnOnce() -> Result<T, ModuleError>,
    ) -> Result<(), ModuleError> {
        if self.0.get().is_none() {
            let _ = self.0.set((device.registryID(), make()?));
        }
        match self.0.get() {
            Some((made, _)) if *made != device.registryID() => Err(ModuleError::failed("made for another device")),
            _ => Ok(()),
        }
    }
}

// MARK: invert

/// The pipeline state and the argument table that binds its input and output.
type Kernel = (Retained<ProtocolObject<dyn MTLComputePipelineState>>, Retained<ProtocolObject<dyn MTL4ArgumentTable>>);

pub(crate) struct InvertNode {
    host: ModuleHost,
    kernel: Prepared<Kernel>,
}

impl InvertNode {
    pub(crate) fn new(host: ModuleHost) -> Self {
        Self { host, kernel: Prepared::new() }
    }

    fn library(&self) -> Option<PathBuf> {
        Some(self.host.resources_directory().ok()?.join("Invert.metallib")).filter(|library| library.exists())
    }
}

impl Drop for InvertNode {
    fn drop(&mut self) {
        count_drop();
    }
}

impl ShaderNode for InvertNode {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor { is_pointwise: true, ..NodeDescriptor::new(id("invert"), Hook::Main) }
    }

    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        self.library().ok_or_else(|| ModuleError::failed("no Invert.metallib"))?;
        Ok(NodeTextures { output: *input, scratch: Vec::new() })
    }
}

impl Metal4ShaderNode for InvertNode {
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        count("invert_prepare");
        self.kernel.make(device, || {
            let failed = |error: Retained<objc2_foundation::NSError>| ModuleError::failed(error.to_string());
            let path = self.library().ok_or_else(|| ModuleError::failed("no Invert.metallib"))?;
            let url = NSURL::fileURLWithPath(&NSString::from_str(&path.to_string_lossy()));
            let library = device.newLibraryWithURL_error(&url).map_err(failed)?;
            let function = library
                .newFunctionWithName(&NSString::from_str("flow_invert"))
                .ok_or_else(|| ModuleError::failed("no flow_invert"))?;
            let state = device.newComputePipelineStateWithFunction_error(&function).map_err(failed)?;
            let descriptor = MTL4ArgumentTableDescriptor::new();
            descriptor.setMaxTextureBindCount(2);
            Ok((state, device.newArgumentTableWithDescriptor_error(&descriptor).map_err(failed)?))
        })
    }

    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4NodePass<'_>) {
        count("invert_encode");
        let Some((state, table)) = self.kernel.value() else { return };
        unsafe {
            table.setTexture_atIndex(pass.input.texture.gpuResourceID(), 0);
            table.setTexture_atIndex(pass.output.gpuResourceID(), 1);
        }
        encoder.setComputePipelineState(state);
        encoder.setArgumentTable(Some(table));
        let width = state.threadExecutionWidth();
        encoder.dispatchThreads_threadsPerThreadgroup(
            MTLSize { width: pass.output.width(), height: pass.output.height(), depth: 1 },
            MTLSize { width, height: (state.maxTotalThreadsPerThreadgroup() / width / 2).max(1), depth: 1 },
        );
    }
}

// MARK: probe

/// Records what Flow passes; `encode` must not allocate, as on the Render thread. Fractions are stored × 1000.
pub(crate) struct ProbeNode {
    id: String,
    residency: Prepared<Retained<ProtocolObject<dyn MTLResidencySet>>>,
}

impl ProbeNode {
    pub(crate) fn new(id: String) -> Self {
        Self { id, residency: Prepared::new() }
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

/// FLOW_DISPLAY_FORMAT_* of flow_module.h.
fn code(format: DisplayPixelFormat) -> i64 {
    use flow_module_sdk::sys::*;
    match format {
        DisplayPixelFormat::Bgra8Unorm => FLOW_DISPLAY_FORMAT_BGRA8.into(),
        DisplayPixelFormat::Rgb10a2Unorm => FLOW_DISPLAY_FORMAT_RGB10A2.into(),
        DisplayPixelFormat::Bgr10a2Unorm => FLOW_DISPLAY_FORMAT_BGR10A2.into(),
        DisplayPixelFormat::Rgba16Float => FLOW_DISPLAY_FORMAT_RGBA16F.into(),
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
                    "hook {} scaled {}x{}",
                    swift_case(format!("{:?}", context.hook)),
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
                pixel_format: DisplayPixelFormat::Rgba16Float,
                offset: [0.25, -0.5],
            },
            scratch: vec![
                ScratchTexture {
                    size: PixelSize { width: size.width / 4, height: size.height / 4 },
                    format: ScratchFormat::R16Float,
                },
                ScratchTexture { size, format: ScratchFormat::Rgba32Float },
            ],
        })
    }

    fn set_quality(&self, level: u32) {
        store("probe_quality", level.into());
    }
}

impl Metal4ShaderNode for ProbeNode {
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        count("probe_prepare");
        self.residency.make(device, || {
            device
                .newResidencySetWithDescriptor_error(&MTLResidencySetDescriptor::new())
                .map_err(|error| ModuleError::failed(error.to_string()))
        })
    }

    fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4NodePass<'_>) {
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
        record(Recorded::Uniforms, pass.uniforms.len() as i64);
        record(Recorded::Headroom, thousandths(pass.headroom));
        record(Recorded::FrameInfoLength, FrameInfo::LENGTH as i64);
        pass.frame_info.store(pass.uniforms);
        // FlowFrameInfo.frame, after the float4 size and float2 textureOffset.
        let frame = pass.uniforms.get(24..28).and_then(|bytes| bytes.try_into().ok()).unwrap_or_default();
        record(Recorded::Frame, u32::from_ne_bytes(frame).into());
    }

    fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        self.residency.value().map(|set| &**set)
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
        Ok(NodeTextures { output: *input, scratch: Vec::new() })
    }
}

impl Metal4ShaderNode for BrokenNode {
    fn prepare(&self, _device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        count("broken_prepare");
        Err(ModuleError::failed("broken on purpose"))
    }

    fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, _pass: Metal4NodePass<'_>) {}
}
