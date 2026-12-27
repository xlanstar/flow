//! Display Graph nodes, `Metal4ComputeKernel`, and `ModuleHost::make_shader_library`, through `testing::TestHost`.

use flow_module_sdk::objc2::rc::Retained;
use flow_module_sdk::objc2::runtime::{NSObject, ProtocolObject};
use flow_module_sdk::objc2::{ClassType, Message, define_class, msg_send};
use flow_module_sdk::objc2_foundation::NSString;
use flow_module_sdk::objc2_metal::{
    MTL4ComputeCommandEncoder, MTLCreateSystemDefaultDevice, MTLDevice, MTLGPUFamily, MTLLibrary, MTLResidencySet,
    MTLResidencySetDescriptor,
};
use flow_module_sdk::testing::TestHost;
use flow_module_sdk::*;
use std::cell::{Cell, RefCell};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

const MODULE_ID: &str = "com.example.test";

fn probe_descriptor(id: String) -> NodeDescriptor {
    NodeDescriptor {
        reads_input: false,
        color_space: Some(NodeColorSpace::LinearRgb),
        quality_levels: 2,
        properties: vec!["com.example.strength".into()],
        bindings: vec!["MAIN".into(), "NATIVE".into()],
        saved_texture: Some("PROBE".into()),
        ..NodeDescriptor::new(id, Hook::PlaneScaled(VideoPlane::Chroma))
    }
}

/// What the probe's `configure` last received.
static CONFIGURED: Mutex<Option<(NodeSpec, NodeContext)>> = Mutex::new(None);

/// The probe's states dropped.
static STATES_DROPPED: AtomicUsize = AtomicUsize::new(0);

/// The probe's state for a plan.
struct ProbeState;

impl Drop for ProbeState {
    fn drop(&mut self) {
        STATES_DROPPED.fetch_add(1, Ordering::Relaxed);
    }
}

/// Twice its input's width, the context's `scratch` count of scratch textures, and a `ProbeState`.
struct Probe(ModuleHost, String);

impl ShaderNode for Probe {
    fn descriptor(&self) -> NodeDescriptor {
        probe_descriptor(self.1.clone())
    }

    fn configure(&self, input: &NodeSpec, context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        *CONFIGURED.lock().unwrap() = Some((*input, context.clone()));
        let scratch = context.properties.get("scratch").and_then(PropertyValue::as_f64).unwrap_or(0.0) as usize;
        let size = PixelSize { width: input.size.width * 2, height: input.size.height };
        Ok(NodeTextures {
            output: NodeSpec { size, pixel_format: TextureFormat::Rgba16Float, offset: [0.25, -0.5] },
            scratch: vec![ScratchTexture { size: input.size, format: TextureFormat::Rg32Float }; scratch],
            state: Some(Arc::new(ProbeState)),
        })
    }

    fn set_quality(&self, level: u32) {
        self.0.log(LogLevel::Info, &format!("quality {level}"));
    }
}

impl Metal4ShaderNode for Probe {
    fn prepare(&self, _device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        Ok(())
    }

    fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, _pass: Metal4NodePass<'_>) {}
}

thread_local! {
    /// The host of the last module this thread made.
    static HOST: Cell<Option<ModuleHost>> = const { Cell::new(None) };
    static REFUSALS: RefCell<Vec<String>> = const { RefCell::new(Vec::new()) };
}

/// Registers a probe, and nodes Flow cannot run, whose refusals it keeps in `REFUSALS`.
struct Nodes(ModuleHost);

impl FlowModule for Nodes {
    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        HOST.set(Some(host));
        Ok(Self(host))
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        let host = self.0;
        let refused = [
            components.register_display_node(Plain(NodeDescriptor::new(
                host.component_id("nowhere"),
                Hook::PlaneScaled(VideoPlane::Luma),
            ))),
            components.register_display_node(Plain(NodeDescriptor::new("com.example.other.node", Hook::Main))),
        ];
        REFUSALS.set(refused.into_iter().map(|result| result.unwrap_err().to_string()).collect());
        components.register_display_node(Probe(host, host.component_id("probe")))
    }
}

struct Plain(NodeDescriptor);

impl ShaderNode for Plain {
    fn descriptor(&self) -> NodeDescriptor {
        self.0.clone()
    }

    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        Ok(NodeTextures::new(*input))
    }
}

impl Metal4ShaderNode for Plain {
    fn prepare(&self, _device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        Ok(())
    }

    fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, _pass: Metal4NodePass<'_>) {}
}

fn load(capabilities: &[Capability]) -> TestHost {
    TestHost::builder().module_id(MODULE_ID).capabilities(capabilities).load::<Nodes>().unwrap()
}

#[test]
fn nodes_pass_their_descriptor_and_refusals() {
    let host = load(Capability::ALL);
    host.activate().unwrap();
    assert_eq!(
        REFUSALS.take(),
        [
            "Flow runs no nodes at the hook of com.example.test.nowhere (failed)",
            r#"component id "com.example.other.node" must start with "com.example.test." (the manifest's id and a dot) (failed)"#,
        ]
    );
    let probe = host.display_node("probe").unwrap();
    assert_eq!(probe.descriptor, probe_descriptor("com.example.test.probe".into()));
    probe.set_quality(1);
    assert_eq!(host.logs().last().unwrap().message, "quality 1");
    assert!(probe.residency_set().is_none());
    assert_eq!(probe.prepare(as_device(&other_device())), Ok(()));

    let older = load(&[Capability::DISPLAY_NODE]);
    let lacks = ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks display.node.metal4");
    assert_eq!(older.activate(), Err(lacks));
}

/// The only test that configures the probe, which records what it received in a static.
#[test]
fn configure_passes_the_context_and_reads_the_textures() {
    let host = load(Capability::ALL);
    host.activate().unwrap();
    let probe = host.display_node("probe").unwrap();
    let size = |width, height| PixelSize { width, height };
    let input = NodeSpec { size: size(640, 360), pixel_format: TextureFormat::Rg32Float, offset: [0.0, 0.125] };
    let object = |pairs: &[(&str, PropertyValue)]| {
        PropertyValue::Object(pairs.iter().map(|(key, value)| ((*key).into(), value.clone())).collect())
    };
    let properties = [
        ("scratch", PropertyValue::Int(2)),
        ("double", PropertyValue::Double(0.5)),
        ("whole", PropertyValue::Double(2.0)),
        ("size", object(&[("width", PropertyValue::Int(7)), ("height", PropertyValue::Int(9))])),
        (
            "array",
            PropertyValue::Array(vec![
                PropertyValue::Bool(true),
                PropertyValue::Null,
                PropertyValue::String("a".into()),
            ]),
        ),
    ];
    let context = NodeContext {
        properties: properties.into_iter().map(|(key, value)| (key.to_owned(), value)).collect(),
        source_peak: Some(1000.0),
        bindings: [(
            "MAIN".to_owned(),
            NodeSpec { size: size(320, 180), pixel_format: TextureFormat::Rg16Float, offset: [0.5, -0.25] },
        )]
        .into(),
        ..NodeContext::new(Hook::Scaled, size(1920, 1080), size(1280, 720))
    };
    let textures = probe.configure(&input, &context).unwrap();
    assert_eq!(CONFIGURED.lock().unwrap().take(), Some((input, context.clone())));
    let output = NodeSpec { size: size(1280, 360), pixel_format: TextureFormat::Rgba16Float, offset: [0.25, -0.5] };
    let scratch = ScratchTexture { size: size(640, 360), format: TextureFormat::Rg32Float };
    assert!(textures.state.is_some(), "The module's state, as Flow holds it");
    assert_eq!(textures, NodeTextures { output, scratch: vec![scratch; 2], state: textures.state.clone() });
    // Flow's `state_release` drops it once Flow lets go of it.
    let dropped = STATES_DROPPED.load(Ordering::Relaxed);
    drop(textures);
    assert_eq!(STATES_DROPPED.load(Ordering::Relaxed), dropped + 1);

    let mut many = context;
    many.properties.insert("scratch".into(), PropertyValue::Int(33));
    assert_eq!(probe.configure(&input, &many), Err(ModuleError::failed("33 scratch textures, Flow takes 32")));
}

// MARK: Shader libraries and kernels

define_class!(
    /// Another device, as far as `registryID` tells: all `Metal4ComputeKernel::prepare` asks of a device it has a
    /// pipeline for, and what `make_shader_library` takes before it loads a library.
    #[unsafe(super(NSObject))]
    #[name = "FlowModuleSDKTestsOtherDevice"]
    struct OtherDevice;

    impl OtherDevice {
        #[unsafe(method(registryID))]
        fn registry_id(&self) -> u64 {
            u64::MAX
        }
    }
);

fn other_device() -> Retained<OtherDevice> {
    unsafe { msg_send![OtherDevice::class(), new] }
}

fn as_device(device: &OtherDevice) -> &ProtocolObject<dyn MTLDevice> {
    unsafe { &*std::ptr::from_ref(device).cast() }
}

/// A directory of its own for `name`'s resources, empty.
fn resources(name: &str) -> PathBuf {
    let directory = std::env::temp_dir().join(format!("flow-module-sdk-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&directory);
    std::fs::create_dir_all(&directory).unwrap();
    directory
}

/// `None` in CI's virtual machine, which also makes no residency set.
fn metal4_device() -> Option<Retained<ProtocolObject<dyn MTLDevice>>> {
    MTLCreateSystemDefaultDevice().filter(|device| device.supportsFamily(MTLGPUFamily::Metal4))
}

/// Flow's Invert.metal and its test modules' InvertSample.metal compiled into `directory`, and a Metal 4 device; `None`
/// without either.
fn invert_library(directory: &Path) -> Option<Retained<ProtocolObject<dyn MTLDevice>>> {
    let device = metal4_device()?;
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let shaders =
        [root.join("Modules/Metal/Shaders/Invert.metal"), root.join("Modules/External/TestModules/InvertSample.metal")];
    let output = directory.join("Invert.metallib");
    let compiled = Command::new("xcrun").args(["metal", "-std=metal4.0", "-o"]).arg(&output).args(&shaders).status();
    compiled.is_ok_and(|status| status.success()).then_some(device)
}

/// Keeps nothing but its host.
struct Bare;

impl FlowModule for Bare {
    const USES: &'static [Capability] = &[];

    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        HOST.set(Some(host));
        Ok(Self)
    }

    fn activate(&mut self, _components: &ComponentRegistry) -> Result<(), ModuleError> {
        Ok(())
    }
}

fn bare_host(resources: Option<&Path>) -> ModuleHost {
    let builder = TestHost::builder().module_id(MODULE_ID);
    let builder = match resources {
        Some(directory) => builder.resources(directory),
        None => builder,
    };
    builder.load::<Bare>().unwrap();
    HOST.get().unwrap()
}

/// Nodes that keep their input's spec.
struct Copies(ModuleHost);

impl FlowModule for Copies {
    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        Ok(Self(host))
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        for (name, hook) in
            [("luma", Hook::Plane(VideoPlane::Luma)), ("chroma", Hook::Plane(VideoPlane::Chroma)), ("main", Hook::Main)]
        {
            components.register_display_node(Plain(NodeDescriptor::new(self.0.component_id(name), hook)))?;
        }
        Ok(())
    }
}

#[test]
fn configure_refuses_a_format_without_the_pictures_channels() {
    let host = TestHost::builder().module_id(MODULE_ID).load::<Copies>().unwrap();
    host.activate().unwrap();
    let configure = |name: &str, pixel_format| {
        let node = host.display_node(name).unwrap();
        let input = NodeSpec { size: PixelSize { width: 4, height: 4 }, pixel_format, offset: [0.0; 2] };
        node.configure(&input, &NodeContext::new(node.descriptor.hook, input.size, input.size))
            .map(|textures| textures.output.pixel_format)
    };
    assert_eq!(configure("luma", TextureFormat::R16Float).unwrap(), TextureFormat::R16Float);
    assert_eq!(configure("chroma", TextureFormat::Rg16Float).unwrap(), TextureFormat::Rg16Float);
    assert_eq!(configure("main", TextureFormat::Rgba32Float).unwrap(), TextureFormat::Rgba32Float);
    let refusal = configure("main", TextureFormat::Rg16Float).unwrap_err();
    assert_eq!(refusal.message, "writes Rg16Float, which lacks channels of the picture at Main");
    assert!(configure("chroma", TextureFormat::R32Float).is_err());
}

#[test]
fn make_shader_library_loads_the_only_metallib_or_the_named_one() {
    let other = other_device();
    let device = as_device(&other);
    let failed = |message: String| Err(ModuleError::failed(message));
    let without = bare_host(None).make_shader_library(device, None).map(|_| ());
    assert_eq!(without, Err(ModuleError::new(ErrorCode::FAILED, "the bundle has no Contents/Resources")));

    let directory = resources("libraries");
    let host = bare_host(Some(&directory));
    let shown = directory.display();
    assert_eq!(host.make_shader_library(device, None).map(|_| ()), failed(format!("no .metallib in {shown}")));
    std::fs::write(directory.join("Other.metallib"), b"MTLB").unwrap();
    let zebra = failed(format!("no Zebra.metallib in {shown} (has Other.metallib)"));
    assert_eq!(host.make_shader_library(device, Some("Zebra")).map(|_| ()), zebra);
    std::fs::write(directory.join("Invert.metallib"), b"MTLB").unwrap();
    let both = failed(format!("{shown} has Invert.metallib, Other.metallib; pass a name"));
    assert_eq!(host.make_shader_library(device, None).map(|_| ()), both);

    std::fs::remove_file(directory.join("Other.metallib")).unwrap();
    if let Some(device) = invert_library(&directory) {
        let library = host.make_shader_library(&device, None).unwrap();
        let function = library.newFunctionWithName(&NSString::from_str("flow_invert"));
        assert!(function.is_some());
        assert!(host.make_shader_library(&device, Some("Invert")).is_ok());
    }
    std::fs::remove_dir_all(directory).unwrap();
}

#[test]
fn kernels_prepare_once_for_one_device() {
    let directory = resources("kernel");
    let Some(device) = invert_library(&directory) else { return };
    let host = bare_host(Some(&directory));
    let library = || host.make_shader_library(&device, None);
    let missing = Metal4ComputeKernel::new("nothing", 0, 0).prepare(&device, library);
    assert_eq!(missing, Err(ModuleError::failed("no function nothing in the library")));
    let kernel = Metal4ComputeKernel::new("flow_invert", 2, 0);
    kernel.prepare(&device, library).unwrap();
    kernel.prepare(&device, || Err(ModuleError::failed("made again"))).unwrap();
    let other = other_device();
    let refused = kernel.prepare(as_device(&other), library);
    assert_eq!(refused, Err(ModuleError::failed("flow_invert was made for another device")));
    std::fs::remove_dir_all(directory).unwrap();
}

#[test]
fn node_objects_are_made_once_for_one_device() {
    let Some(device) = metal4_device() else { return };
    let residency = Metal4NodeObject::<dyn MTLResidencySet>::new();
    assert!(residency.get().is_none());
    let failed = residency.prepare(&device, || Err(ModuleError::failed("no set"))).map(|_| ());
    assert_eq!(failed, Err(ModuleError::failed("no set")));
    let make = || Ok(device.newResidencySetWithDescriptor_error(&MTLResidencySetDescriptor::new())?);
    let made = std::ptr::from_ref(residency.prepare(&device, make).unwrap());
    let again = residency.prepare(&device, || Err(ModuleError::failed("made again"))).unwrap();
    assert!(std::ptr::eq(again, made) && std::ptr::eq(residency.get().unwrap(), made));
    let other = other_device();
    let refused = residency.prepare(as_device(&other), make).map(|_| ());
    assert_eq!(refused, Err(ModuleError::failed("a Metal object of the node was made for another device")));
}

/// Registers `sampler`, whose function is InvertSample.metal's `flow_invert_sample`, as a module ships it, and
/// `missing`, whose function the library lacks.
struct Samplers;

impl FlowModule for Samplers {
    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        HOST.set(Some(host));
        Ok(Self)
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        let host = HOST.get().unwrap();
        components.register_sampler_node(Sampler {
            host,
            id: "sampler",
            function: "flow_invert_sample",
            library: Metal4NodeObject::new(),
        })?;
        components.register_sampler_node(Sampler {
            host,
            id: "missing",
            function: "flow_no_such_sample",
            library: Metal4NodeObject::new(),
        })
    }
}

struct Sampler {
    host: ModuleHost,
    id: &'static str,
    function: &'static str,
    library: Metal4NodeObject<dyn MTLLibrary>,
}

impl ShaderNode for Sampler {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor::new(self.host.component_id(self.id), Hook::Scaled)
    }

    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        Ok(NodeTextures { state: Some(Arc::new(0.5f32)), ..NodeTextures::new(*input) })
    }
}

impl Metal4SamplerNode for Sampler {
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<Metal4SamplerFunction, ModuleError> {
        let library = self.library.prepare(device, || self.host.make_shader_library(device, None))?;
        Ok(Metal4SamplerFunction { library: library.retain(), name: self.function.into(), constants: None })
    }

    /// White, scaled by the plan's state.
    fn encode(&self, mut pass: Metal4SamplerPass<'_>) {
        let white = pass.state::<f32>().copied().unwrap_or(1.0);
        pass.store_uniform(0, &[white; 4]);
    }
}

/// Flow reads a sampler's function from `prepare` each time, which the library must have, and its `encode` writes the
/// uniforms with the plan's state.
#[test]
fn samplers_give_their_function_and_write_uniforms() {
    let directory = resources("sampler");
    let Some(device) = invert_library(&directory) else { return };
    let host = TestHost::builder().module_id(MODULE_ID).resources(&directory).load::<Samplers>().unwrap();
    host.activate().unwrap();
    let sampler = host.display_node("sampler").unwrap();
    assert!(sampler.is_sampler);
    assert_eq!(sampler.prepare(&device), Ok(()));
    assert_eq!(sampler.prepare(&device), Ok(()));
    let missing = ModuleError::failed("the library has no function flow_no_such_sample");
    assert_eq!(host.display_node("missing").unwrap().prepare(&device), Err(missing));
    let size = PixelSize { width: 2, height: 2 };
    let input = NodeSpec { size, pixel_format: TextureFormat::Rgba16Float, offset: [0.0; 2] };
    let textures = sampler.configure(&input, &NodeContext::new(Hook::Scaled, size, size)).unwrap();
    let mut uniforms = [0u8; 256];
    sampler.encode_uniforms(&mut uniforms, 1.0, &textures);
    assert_eq!(uniforms[..16], [0.5f32; 4].map(f32::to_ne_bytes).concat()[..]);
    drop(host);

    let without: Vec<Capability> = Capability::ALL
        .iter()
        .copied()
        .filter(|capability| *capability != Capability::DISPLAY_SAMPLER_METAL4)
        .collect();
    let older = TestHost::builder().module_id(MODULE_ID).capabilities(&without).load::<Samplers>().unwrap();
    let lacks = ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks display.sampler.metal4");
    assert_eq!(older.activate(), Err(lacks));
    std::fs::remove_dir_all(directory).unwrap();
}
