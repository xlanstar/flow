//! The bridges against a fake Flow that keeps what the module registers, in one process without the test harness: the
//! tests share the fake's state, so they run in order.

use flow_module_sdk::FlowModule;
use flow_module_sdk::sys::*;
use flow_module_sdk::*;
use std::ffi::c_void;
use std::mem::offset_of;
use std::ptr;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

fn main() {
    entry_fills_the_module();
    entry_fails_with_the_modules_error();
    refused_registrations_drop_the_factory();
    a_panic_fails_the_call();
    packets_pass_their_count_to_flow();
    older_structs_read_as_zero_past_their_size();
    nodes_pass_their_descriptor_and_runtime();
    nodes_flow_refuses_or_cannot_run_are_dropped();
    configure_reads_the_spec_and_context_and_fills_the_textures();
    encode_reads_the_pass_and_skips_one_missing_a_texture();
    frame_info_length_is_the_shader_abis();
    println!("bridges: all passed");
}

// MARK: Fake Flow

const MODULE_ID: &str = "com.example.test";
struct Capabilities([FlowStr; 5]);
unsafe impl Sync for Capabilities {}
static CAPABILITIES: Capabilities = Capabilities([
    str_of(c"media.source"),
    str_of(c"media.demuxer"),
    str_of(c"video.decoder"),
    str_of(c"audio.decoder"),
    str_of(c"subtitle.decoder"),
]);

const fn str_of(text: &'static std::ffi::CStr) -> FlowStr {
    FlowStr { data: text.as_ptr(), length: text.count_bytes() as u64 }
}

fn text(text: FlowStr) -> String {
    if text.data.is_null() {
        return String::new();
    }
    String::from_utf8_lossy(unsafe { std::slice::from_raw_parts(text.data.cast(), text.length as usize) }).into_owned()
}

static LOGS: Mutex<Vec<String>> = Mutex::new(Vec::new());
static DEMUXERS: Mutex<Vec<(String, SendFactory)>> = Mutex::new(Vec::new());

#[derive(Clone, Copy)]
struct SendFactory(FlowDemuxerFactory);
unsafe impl Send for SendFactory {}

unsafe extern "C" fn log(_ctx: *mut c_void, _level: i32, message: FlowStr) {
    LOGS.lock().unwrap().push(text(message));
}

unsafe extern "C" fn error_set(_ctx: *mut c_void, error: *mut FlowError, message: FlowStr) {
    unsafe { error_clear(ptr::null_mut(), error) };
    let copy = Box::leak(text(message).into_bytes().into_boxed_slice());
    unsafe { (*error).message = FlowStr { data: copy.as_ptr().cast(), length: copy.len() as u64 } };
}

unsafe extern "C" fn error_clear(_ctx: *mut c_void, error: *mut FlowError) {
    let message = unsafe { (*error).message };
    if !message.data.is_null() {
        drop(unsafe {
            Box::from_raw(ptr::slice_from_raw_parts_mut(message.data.cast_mut().cast::<u8>(), message.length as usize))
        });
    }
    unsafe { (*error).message = FlowStr { data: ptr::null(), length: 0 } };
}

struct Reference {
    count: AtomicUsize,
    object: *mut c_void,
    release: Option<unsafe extern "C" fn(*mut c_void)>,
}

unsafe extern "C" fn ref_make(
    _ctx: *mut c_void,
    object: *mut c_void,
    release: Option<unsafe extern "C" fn(*mut c_void)>,
) -> *mut FlowRef {
    Box::into_raw(Box::new(Reference { count: AtomicUsize::new(1), object, release })).cast()
}

unsafe extern "C" fn ref_retain(_ctx: *mut c_void, reference: *mut FlowRef) {
    unsafe { &*reference.cast::<Reference>() }.count.fetch_add(1, Ordering::Relaxed);
}

unsafe extern "C" fn ref_release(_ctx: *mut c_void, reference: *mut FlowRef) {
    let counted = reference.cast::<Reference>();
    if unsafe { &*counted }.count.fetch_sub(1, Ordering::Relaxed) == 1 {
        let reference = unsafe { Box::from_raw(counted) };
        if let Some(release) = reference.release {
            unsafe { release(reference.object) };
        }
    }
}

fn reference_count(reference: *mut FlowRef) -> usize {
    unsafe { &*reference.cast::<Reference>() }.count.load(Ordering::Relaxed)
}

/// Keeps demuxers whose id starts with the module's; refuses others.
unsafe extern "C" fn register_demuxer(
    _ctx: *mut c_void,
    info: *const FlowComponentInfo,
    factory: *const FlowDemuxerFactory,
    error: *mut FlowError,
) -> i32 {
    let id = text(unsafe { (*info).id });
    if !id.starts_with(&format!("{MODULE_ID}.")) {
        unsafe { error_set(ptr::null_mut(), error, str_of(c"refused")) };
        return FLOW_ERROR_FAILED;
    }
    DEMUXERS.lock().unwrap().push((id, SendFactory(unsafe { *factory })));
    FLOW_OK
}

fn host() -> FlowHost {
    FlowHost {
        size: size_of::<FlowHost>() as u32,
        ctx: ptr::null_mut(),
        capabilities: CAPABILITIES.0.as_ptr(),
        capability_count: CAPABILITIES.0.len() as u32,
        log: Some(log),
        error_set: Some(error_set),
        ref_make: Some(ref_make),
        ref_retain: Some(ref_retain),
        ref_release: Some(ref_release),
        error_clear: Some(error_clear),
        storage_directory: None,
        resources_directory: None,
        module_id: FlowStr { data: MODULE_ID.as_ptr().cast(), length: MODULE_ID.len() as u64 },
    }
}

fn registry() -> FlowComponentRegistry {
    FlowComponentRegistry {
        size: size_of::<FlowComponentRegistry>() as u32,
        register_demuxer: Some(register_demuxer),
        ..Default::default()
    }
}

fn new_error() -> FlowError {
    FlowError { size: size_of::<FlowError>() as u32, ..Default::default() }
}

/// A ComponentRegistry of `flow` and the host, as a module that `activate` passes them to keeps them.
fn activated(flow: &FlowComponentRegistry) -> (ComponentRegistry, ModuleHost) {
    struct Kept(ComponentRegistry, ModuleHost);
    unsafe impl Send for Kept {}
    static KEPT: Mutex<Option<Kept>> = Mutex::new(None);
    struct Keeper(ModuleHost);
    impl FlowModule for Keeper {
        const USES: &'static [Capability] = &[];
        fn new(host: ModuleHost) -> Result<Self, ModuleError> {
            Ok(Self(host))
        }
        fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
            *KEPT.lock().unwrap() = Some(Kept(components.clone(), self.0));
            Ok(())
        }
    }
    let mut module = flow_module_sdk_sys::FlowModule {
        size: size_of::<flow_module_sdk_sys::FlowModule>() as u32,
        ..Default::default()
    };
    assert_eq!(unsafe { entry::<Keeper>(Box::leak(Box::new(host())), &mut module, &mut new_error()) }, FLOW_OK);
    assert_eq!(unsafe { module.activate.unwrap()(module.ctx, flow, &mut new_error()) }, FLOW_OK);
    let kept = KEPT.lock().unwrap().take().unwrap();
    (kept.0, kept.1)
}

// MARK: Module

static DROPPED_MODULE: AtomicBool = AtomicBool::new(false);
static DROPPED_FACTORIES: AtomicUsize = AtomicUsize::new(0);

struct TestModule {
    host: ModuleHost,
    demuxer_id: String,
}

flow_module!(TestModule);

impl FlowModule for TestModule {
    const USES: &'static [Capability] = &[Capability::MEDIA_DEMUXER, Capability("x-test")];

    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        Ok(Self { host, demuxer_id: format!("{}.demuxer", host.module_id()) })
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        self.host.log(LogLevel::Info, "activated");
        components.register_demuxer(TestDemuxerFactory { id: self.demuxer_id.clone(), host: self.host, panics: false })
    }
}

impl Drop for TestModule {
    fn drop(&mut self) {
        DROPPED_MODULE.store(true, Ordering::Relaxed);
    }
}

struct Incompatible;

impl FlowModule for Incompatible {
    const USES: &'static [Capability] = &[];

    fn new(_host: ModuleHost) -> Result<Self, ModuleError> {
        Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks x-test"))
    }

    fn activate(&mut self, _components: &ComponentRegistry) -> Result<(), ModuleError> {
        Ok(())
    }
}

struct TestDemuxerFactory {
    id: String,
    host: ModuleHost,
    panics: bool,
}

impl Drop for TestDemuxerFactory {
    fn drop(&mut self) {
        DROPPED_FACTORIES.fetch_add(1, Ordering::Relaxed);
    }
}

impl DemuxerFactory for TestDemuxerFactory {
    type Product = TestDemuxer;

    fn id(&self) -> &str {
        &self.id
    }

    fn probe(&self, _source: &HostMediaSource) -> ProbeScore {
        ProbeScore::CERTAIN
    }

    fn make(&self, _source: HostMediaSource, _opener: MediaOpener) -> Result<TestDemuxer, ModuleError> {
        assert!(!self.panics, "boom");
        Ok(TestDemuxer { host: self.host })
    }
}

struct TestDemuxer {
    host: ModuleHost,
}

static RELEASED: AtomicUsize = AtomicUsize::new(0);

/// Counts its drop in RELEASED.
struct Bytes([u8; 12]);

impl AsRef<[u8]> for Bytes {
    fn as_ref(&self) -> &[u8] {
        &self.0
    }
}

impl Drop for Bytes {
    fn drop(&mut self) {
        RELEASED.fetch_add(1, Ordering::Relaxed);
    }
}

impl Demuxer for TestDemuxer {
    fn tracks(&self) -> Vec<Track> {
        vec![Track::new(0, TrackFormat::Other)]
    }

    fn set_enabled_tracks(&mut self, _indices: &[i32]) {}

    fn read_packet(&mut self) -> Result<Option<Packet>, ModuleError> {
        let bytes = self.host.share_bytes(Bytes([7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]));
        Ok(Some(Packet::new(0, bytes, 8)))
    }

    fn seek(&mut self, _time: MediaTime, _mode: SeekMode) -> Result<(), ModuleError> {
        Err(std::io::Error::other("no seeking").into())
    }
}

/// A demuxer of `factory` on a source that is never read.
fn make_demuxer(factory: &FlowDemuxerFactory) -> (i32, FlowDemuxer, String) {
    let source = FlowMediaSource { size: size_of::<FlowMediaSource>() as u32, ..Default::default() };
    let opener = FlowMediaOpener { size: size_of::<FlowMediaOpener>() as u32, ..Default::default() };
    let mut demuxer = FlowDemuxer { size: size_of::<FlowDemuxer>() as u32, ..Default::default() };
    let mut error = new_error();
    let code = unsafe { factory.make.unwrap()(factory.ctx, &source, &opener, &mut demuxer, &mut error) };
    let message = text(error.message);
    unsafe { error_clear(ptr::null_mut(), &mut error) };
    (code, demuxer, message)
}

// MARK: Tests

fn entry_fills_the_module() {
    let flow = Box::leak(Box::new(host()));
    let mut module = flow_module_sdk_sys::FlowModule {
        size: size_of::<flow_module_sdk_sys::FlowModule>() as u32,
        ..Default::default()
    };
    assert_eq!(unsafe { flow_module_v0(flow, &mut module, &mut new_error()) }, FLOW_OK);
    let uses: Vec<String> =
        (0..module.use_count as usize).map(|index| text(unsafe { *module.uses.add(index) })).collect();
    assert_eq!(uses, ["media.demuxer", "x-test"]);

    DEMUXERS.lock().unwrap().clear();
    assert_eq!(unsafe { module.activate.unwrap()(module.ctx, &registry(), &mut new_error()) }, FLOW_OK);
    assert_eq!(LOGS.lock().unwrap().last().map(String::as_str), Some("activated"));
    let (id, factory) = DEMUXERS.lock().unwrap().pop().unwrap();
    assert_eq!(id, "com.example.test.demuxer");
    let dropped = DROPPED_FACTORIES.load(Ordering::Relaxed);
    unsafe { factory.0.destroy.unwrap()(factory.0.ctx) };
    assert_eq!(DROPPED_FACTORIES.load(Ordering::Relaxed), dropped + 1);

    unsafe { module.deactivate.unwrap()(module.ctx) };
    unsafe { module.destroy.unwrap()(module.ctx) };
    assert!(DROPPED_MODULE.load(Ordering::Relaxed));
}

fn entry_fails_with_the_modules_error() {
    let flow = Box::leak(Box::new(host()));
    let mut module = flow_module_sdk_sys::FlowModule {
        size: size_of::<flow_module_sdk_sys::FlowModule>() as u32,
        ..Default::default()
    };
    let mut error = new_error();
    assert_eq!(unsafe { entry::<Incompatible>(flow, &mut module, &mut error) }, FLOW_ERROR_INCOMPATIBLE);
    assert_eq!(text(error.message), "Flow lacks x-test");
    assert!(module.activate.is_none());
}

fn refused_registrations_drop_the_factory() {
    let (components, host) = activated(&registry());
    let dropped = DROPPED_FACTORIES.load(Ordering::Relaxed);
    let result =
        components.register_demuxer(TestDemuxerFactory { id: "com.example.other.demuxer".into(), host, panics: false });
    assert_eq!(result, Err(ModuleError::failed("refused")));
    assert_eq!(DROPPED_FACTORIES.load(Ordering::Relaxed), dropped + 1);
}

fn a_panic_fails_the_call() {
    let (components, host) = activated(&registry());
    DEMUXERS.lock().unwrap().clear();
    components.register_demuxer(TestDemuxerFactory { id: format!("{MODULE_ID}.panics"), host, panics: true }).unwrap();
    let (_, factory) = DEMUXERS.lock().unwrap().pop().unwrap();
    let hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(|_| {}));
    let (code, _, message) = make_demuxer(&factory.0);
    std::panic::set_hook(hook);
    assert_eq!(code, FLOW_ERROR_FAILED);
    assert_eq!(message, "panicked: boom");
    unsafe { factory.0.destroy.unwrap()(factory.0.ctx) };
}

/// A demuxer's packet passes its count to Flow; a decoder that retains its bytes counts it until it drops them.
fn packets_pass_their_count_to_flow() {
    let flow = FlowComponentRegistry { register_audio_decoder: Some(register_audio_decoder), ..registry() };
    let (components, host) = activated(&flow);
    DEMUXERS.lock().unwrap().clear();
    components
        .register_demuxer(TestDemuxerFactory { id: format!("{MODULE_ID}.packets"), host, panics: false })
        .unwrap();
    components.register_audio_decoder(AudioFactory).unwrap();
    let (_, factory) = DEMUXERS.lock().unwrap().pop().unwrap();
    let audio = AUDIO.lock().unwrap().take().unwrap().0;
    let (code, demuxer, _) = make_demuxer(&factory.0);
    assert_eq!(code, FLOW_OK);
    assert!(demuxer.cancel.is_none());
    let mut packet = FlowPacket { size: size_of::<FlowPacket>() as u32, ..Default::default() };
    assert_eq!(unsafe { demuxer.read_packet.unwrap()(demuxer.ctx, &mut packet, &mut new_error()) }, FLOW_OK);
    assert_eq!((packet.byte_count, packet.padding, unsafe { *packet.bytes }), (4, 8, 7));
    assert_eq!(reference_count(packet.owner), 1);

    let codec = "flowtest-pcm";
    let format = FlowAudioFormat {
        size: size_of::<FlowAudioFormat>() as u32,
        codec: FlowStr { data: codec.as_ptr().cast(), length: 12 },
        ..Default::default()
    };
    let output = FlowPCMFormat {
        size: size_of::<FlowPCMFormat>() as u32,
        sample_rate: 48_000,
        channel_count: 2,
        ..Default::default()
    };
    let configuration = FlowAudioDecoderConfiguration {
        size: size_of::<FlowAudioDecoderConfiguration>() as u32,
        format: &format,
        output: &output,
    };
    let sink = FlowPCMSink { size: size_of::<FlowPCMSink>() as u32, ..Default::default() };
    let mut decoder = FlowAudioDecoder { size: size_of::<FlowAudioDecoder>() as u32, ..Default::default() };
    assert_eq!(
        unsafe { audio.make.unwrap()(audio.ctx, &configuration, &sink, &mut decoder, &mut new_error()) },
        FLOW_OK
    );
    assert_eq!(unsafe { decoder.decode.unwrap()(decoder.ctx, &packet, &mut new_error()) }, FLOW_OK);
    assert_eq!(reference_count(packet.owner), 2);
    unsafe { decoder.destroy.unwrap()(decoder.ctx) };
    assert_eq!(reference_count(packet.owner), 1);

    let mut error = new_error();
    let time = FlowTime { value: 0, timescale: 1 };
    assert_eq!(unsafe { demuxer.seek.unwrap()(demuxer.ctx, time, FLOW_SEEK_KEYFRAME, &mut error) }, FLOW_ERROR_FAILED);
    assert_eq!(text(error.message), "no seeking");
    unsafe { error_clear(ptr::null_mut(), &mut error) };
    let released = RELEASED.load(Ordering::Relaxed);
    unsafe { ref_release(ptr::null_mut(), packet.owner) };
    assert_eq!(RELEASED.load(Ordering::Relaxed), released + 1);
    unsafe { demuxer.destroy.unwrap()(demuxer.ctx) };
    unsafe { factory.0.destroy.unwrap()(factory.0.ctx) };
    unsafe { audio.destroy.unwrap()(audio.ctx) };
}

static SEEN_BLOCK_ALIGN: Mutex<Option<Option<i32>>> = Mutex::new(None);

struct AudioFactory;

/// Keeps the bytes of the packets it decodes.
struct RetainingDecoder(Vec<SharedBytes>);

impl AudioDecoder for RetainingDecoder {
    fn decode(&mut self, packet: &Packet) -> Result<(), ModuleError> {
        self.0.extend(packet.retain_bytes());
        Ok(())
    }

    fn drain(&mut self) -> Result<(), ModuleError> {
        Ok(())
    }

    fn flush(&mut self) {}
}

impl AudioDecoderFactory for AudioFactory {
    type Product = RetainingDecoder;

    fn id(&self) -> &str {
        "com.example.test.audio"
    }

    fn support(&self, format: &AudioFormat) -> DecoderSupport {
        *SEEN_BLOCK_ALIGN.lock().unwrap() = Some(format.block_align);
        DecoderSupport::None("no".into())
    }

    fn make(&self, _format: AudioFormat, _output: PcmFormat, _sink: PcmSink) -> Result<RetainingDecoder, ModuleError> {
        Ok(RetainingDecoder(Vec::new()))
    }

    fn passthrough_format(&self, format: &AudioFormat) -> Option<PcmFormat> {
        (format.codec == "eac3").then(|| PcmFormat {
            sample_rate: 192_000,
            channel_count: 2,
            passthrough: Some("eac3".into()),
        })
    }
}

static AUDIO: Mutex<Option<SendAudio>> = Mutex::new(None);
struct SendAudio(FlowAudioDecoderFactory);
unsafe impl Send for SendAudio {}

unsafe extern "C" fn register_audio_decoder(
    _ctx: *mut c_void,
    _info: *const FlowComponentInfo,
    factory: *const FlowAudioDecoderFactory,
    _error: *mut FlowError,
) -> i32 {
    *AUDIO.lock().unwrap() = Some(SendAudio(unsafe { *factory }));
    FLOW_OK
}

/// A format written by a module built against a header without `block_align` reads it as absent; a passthrough name
/// stays valid after the call.
fn older_structs_read_as_zero_past_their_size() {
    let flow = FlowComponentRegistry { register_audio_decoder: Some(register_audio_decoder), ..registry() };
    activated(&flow).0.register_audio_decoder(AudioFactory).unwrap();
    let factory = AUDIO.lock().unwrap().take().unwrap().0;
    let codec = "eac3";
    let format = FlowAudioFormat {
        size: offset_of!(FlowAudioFormat, block_align) as u32,
        codec: FlowStr { data: codec.as_ptr().cast(), length: 4 },
        block_align: 8,
        ..Default::default()
    };
    let mut reason = new_error();
    assert_eq!(unsafe { factory.support.unwrap()(factory.ctx, &format, &mut reason) }, FLOW_SUPPORT_NONE);
    assert_eq!(text(reason.message), "no");
    unsafe { error_clear(ptr::null_mut(), &mut reason) };
    assert_eq!(*SEEN_BLOCK_ALIGN.lock().unwrap(), Some(None));

    let mut output = FlowPCMFormat { size: size_of::<FlowPCMFormat>() as u32, ..Default::default() };
    assert_eq!(unsafe { factory.passthrough_format.unwrap()(factory.ctx, &format, &mut output) }, 1);
    assert_eq!((output.sample_rate, output.channel_count, text(output.passthrough)), (192_000, 2, "eac3".into()));
    unsafe { factory.destroy.unwrap()(factory.ctx) };
}

// MARK: Nodes

#[derive(Clone, Copy)]
struct RegisteredNode {
    node: FlowDisplayNode,
    metal4: FlowMetal4Node,
}
unsafe impl Send for RegisteredNode {}

/// Each registered node's id, runtime, descriptor, and vtables.
static NODES: Mutex<Vec<(String, String, String, RegisteredNode)>> = Mutex::new(Vec::new());

/// Keeps nodes whose id starts with the module's; refuses others.
unsafe extern "C" fn register_display_node(
    _ctx: *mut c_void,
    info: *const FlowComponentInfo,
    node: *const FlowDisplayNode,
    error: *mut FlowError,
) -> i32 {
    let id = text(unsafe { (*info).id });
    if !id.starts_with(&format!("{MODULE_ID}.")) {
        unsafe { error_set(ptr::null_mut(), error, str_of(c"refused")) };
        return FLOW_ERROR_FAILED;
    }
    let node = unsafe { *node };
    let metal4 = unsafe { *node.runtime_interface.cast::<FlowMetal4Node>() };
    NODES.lock().unwrap().push((id, text(node.runtime), text(node.descriptor), RegisteredNode { node, metal4 }));
    FLOW_OK
}

static NODE_DROPS: AtomicUsize = AtomicUsize::new(0);
static CONFIGURED: Mutex<Option<(NodeSpec, NodeContext)>> = Mutex::new(None);
static QUALITY: AtomicUsize = AtomicUsize::new(0);

/// What `encode` saw, textures as addresses.
#[derive(Debug, PartialEq)]
struct SeenPass {
    input: (usize, [f64; 2], f32),
    bindings: Vec<(usize, [f64; 2], f32)>,
    scratch: Vec<usize>,
    output: usize,
    uniform_length: usize,
    uniform_address: u64,
    headroom: f64,
    frame_info: Vec<u8>,
}

static SEEN_PASS: Mutex<Option<SeenPass>> = Mutex::new(None);

struct TestNode(NodeDescriptor);

impl Drop for TestNode {
    fn drop(&mut self) {
        NODE_DROPS.fetch_add(1, Ordering::Relaxed);
    }
}

fn address<T: ?Sized>(object: &T) -> usize {
    ptr::from_ref(object).cast::<u8>() as usize
}

impl ShaderNode for TestNode {
    fn descriptor(&self) -> NodeDescriptor {
        self.0.clone()
    }

    /// Twice the input's width, and the context's `scratch` count of scratch textures.
    fn configure(&self, input: &NodeSpec, context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        *CONFIGURED.lock().unwrap() = Some((*input, context.clone()));
        let scratch = context.properties.get("scratch").and_then(PropertyValue::as_f64).unwrap_or(0.0) as usize;
        let size = PixelSize { width: input.size.width * 2, height: input.size.height };
        Ok(NodeTextures {
            output: NodeSpec { size, pixel_format: DisplayPixelFormat::Rgba16Float, offset: [0.25, -0.5] },
            scratch: vec![ScratchTexture { size: input.size, format: ScratchFormat::Rg32Float }; scratch],
        })
    }

    fn set_quality(&self, level: u32) {
        QUALITY.store(level as usize, Ordering::Relaxed);
    }
}

impl Metal4ShaderNode for TestNode {
    fn prepare(&self, _device: &objc2::runtime::ProtocolObject<dyn objc2_metal::MTLDevice>) -> Result<(), ModuleError> {
        Ok(())
    }

    fn encode(
        &self,
        _encoder: &objc2::runtime::ProtocolObject<dyn objc2_metal::MTL4ComputeCommandEncoder>,
        pass: Metal4NodePass<'_>,
    ) {
        let texture = |texture: Metal4NodeTexture<'_>| (address(texture.texture), texture.offset, texture.multiplier);
        pass.frame_info.store(pass.uniforms);
        *SEEN_PASS.lock().unwrap() = Some(SeenPass {
            input: texture(pass.input),
            bindings: pass.bindings.iter().map(texture).collect(),
            scratch: pass.scratch.iter().map(|texture| address(*texture)).collect(),
            output: address(pass.output),
            uniform_length: pass.uniforms.len(),
            uniform_address: pass.uniform_address,
            headroom: pass.headroom,
            frame_info: pass.uniforms[..FrameInfo::LENGTH].to_vec(),
        });
    }
}

fn probe_descriptor(id: &str) -> NodeDescriptor {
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

/// The node registered last, registered as `descriptor`.
fn registered_node(descriptor: NodeDescriptor) -> RegisteredNode {
    let flow = FlowComponentRegistry { register_display_node: Some(register_display_node), ..registry() };
    NODES.lock().unwrap().clear();
    activated(&flow).0.register_display_node(TestNode(descriptor)).unwrap();
    NODES.lock().unwrap().pop().unwrap().3
}

fn nodes_pass_their_descriptor_and_runtime() {
    let flow = FlowComponentRegistry { register_display_node: Some(register_display_node), ..registry() };
    let (components, _) = activated(&flow);
    NODES.lock().unwrap().clear();
    components.register_display_node(TestNode(probe_descriptor(&format!("{MODULE_ID}.probe")))).unwrap();
    components.register_display_node(TestNode(NodeDescriptor::new(format!("{MODULE_ID}.plain"), Hook::Main))).unwrap();
    let nodes = std::mem::take(&mut *NODES.lock().unwrap());
    let described: Vec<(&str, &str, &str)> =
        nodes.iter().map(|(id, runtime, descriptor, _)| (id.as_str(), runtime.as_str(), descriptor.as_str())).collect();
    assert_eq!(
        described,
        [
            (
                "com.example.test.probe",
                "metal4",
                concat!(
                    r#"{"bindings":["MAIN","NATIVE"],"colorSpace":"linearRGB","hook":"plane-scaled(chroma)","#,
                    r#""isPointwise":false,"properties":["com.example.strength"],"qualityLevels":2,"#,
                    r#""readsInput":false,"savedTexture":"PROBE"}"#
                )
            ),
            (
                "com.example.test.plain",
                "metal4",
                r#"{"bindings":[],"hook":"main","isPointwise":false,"properties":[],"qualityLevels":1,"readsInput":true}"#
            ),
        ]
    );
    let (probe, plain) = (nodes[0].3, nodes[1].3);
    assert!(plain.node.set_quality.is_none(), "one quality level");
    unsafe { probe.node.set_quality.unwrap()(probe.node.ctx, 1) };
    assert_eq!(QUALITY.load(Ordering::Relaxed), 1);
    assert!(unsafe { probe.metal4.residency_set.unwrap()(probe.node.ctx) }.is_null());
    let mut error = new_error();
    assert_eq!(
        unsafe { probe.metal4.prepare.unwrap()(probe.node.ctx, ptr::null_mut(), &mut error) },
        FLOW_ERROR_FAILED
    );
    assert_eq!(text(error.message), "no device");
    unsafe { error_clear(ptr::null_mut(), &mut error) };
    let drops = NODE_DROPS.load(Ordering::Relaxed);
    for registered in [probe, plain] {
        unsafe { registered.node.destroy.unwrap()(registered.node.ctx) };
    }
    assert_eq!(NODE_DROPS.load(Ordering::Relaxed), drops + 2);
}

fn nodes_flow_refuses_or_cannot_run_are_dropped() {
    let flow = FlowComponentRegistry { register_display_node: Some(register_display_node), ..registry() };
    let (components, _) = activated(&flow);
    let (older, _) = activated(&registry());
    let drops = NODE_DROPS.load(Ordering::Relaxed);
    let nowhere = components.register_display_node(TestNode(NodeDescriptor::new(
        format!("{MODULE_ID}.nowhere"),
        Hook::PlaneScaled(VideoPlane::Luma),
    )));
    assert_eq!(nowhere, Err(ModuleError::failed("Flow runs no nodes at the hook of com.example.test.nowhere")));
    let other = components.register_display_node(TestNode(NodeDescriptor::new("com.example.other.node", Hook::Main)));
    assert_eq!(other, Err(ModuleError::failed("refused")));
    let unsupported = older.register_display_node(TestNode(NodeDescriptor::new(format!("{MODULE_ID}.n"), Hook::Main)));
    assert_eq!(unsupported.map_err(|error| error.code), Err(ErrorCode::INCOMPATIBLE));
    assert_eq!(NODE_DROPS.load(Ordering::Relaxed), drops + 3);
}

/// Flow's FlowNodeTextures with room for `capacity` scratch textures, zeroed with `size` set.
struct Textures {
    output: Box<FlowNodeSpec>,
    scratch: Vec<FlowScratchTexture>,
    slots: Vec<*mut FlowScratchTexture>,
    flow: FlowNodeTextures,
}

impl Textures {
    fn new(capacity: usize) -> Box<Self> {
        let mut textures = Box::new(Self {
            output: Box::new(FlowNodeSpec { size: size_of::<FlowNodeSpec>() as u32, ..Default::default() }),
            scratch: vec![
                FlowScratchTexture { size: size_of::<FlowScratchTexture>() as u32, ..Default::default() };
                capacity
            ],
            slots: Vec::new(),
            flow: FlowNodeTextures { size: size_of::<FlowNodeTextures>() as u32, ..Default::default() },
        });
        textures.slots = textures.scratch.iter_mut().map(ptr::from_mut).collect();
        textures.flow.output = &mut *textures.output;
        textures.flow.scratch = textures.slots.as_ptr().cast();
        textures.flow.scratch_capacity = capacity as u32;
        textures
    }
}

fn configure(node: &FlowDisplayNode, input: &FlowNodeSpec, context: &str, textures: &mut Textures) -> (i32, String) {
    let mut error = new_error();
    let context = FlowStr { data: context.as_ptr().cast(), length: context.len() as u64 };
    let code = unsafe { node.configure.unwrap()(node.ctx, input, context, &mut textures.flow, &mut error) };
    let message = text(error.message);
    unsafe { error_clear(ptr::null_mut(), &mut error) };
    (code, message)
}

fn configure_reads_the_spec_and_context_and_fills_the_textures() {
    let node = registered_node(NodeDescriptor::new(format!("{MODULE_ID}.configure"), Hook::Scaled)).node;
    let input = FlowNodeSpec {
        size: size_of::<FlowNodeSpec>() as u32,
        width: 640,
        height: 360,
        pixel_format: FLOW_DISPLAY_FORMAT_BGR10A2,
        offset_x: 0.0,
        offset_y: 0.125,
    };
    let context = concat!(
        r#"{"hook": "scaled", "scaledSize": {"width": 1280, "height": 720}, "sourcePeak": 1000, "targetPeak": null,"#,
        r#" "properties": {"scratch": 2, "double": 0.5, "whole": 2.0, "size": {"width": 7, "height": 9},"#,
        r#" "array": [true, null, "a"]}, "unknown": 1,"#,
        r#" "bindings": {"MAIN": {"width": 320, "height": 180, "pixelFormat": 1, "offset": {"x": 0.5, "y": -0.25}}}}"#
    );
    let mut textures = Textures::new(2);
    assert_eq!(configure(&node, &input, context, &mut textures), (FLOW_OK, String::new()));
    let (spec, read) = CONFIGURED.lock().unwrap().take().unwrap();
    let size = |width, height| PixelSize { width, height };
    assert_eq!(
        spec,
        NodeSpec { size: size(640, 360), pixel_format: DisplayPixelFormat::Bgr10a2Unorm, offset: [0.0, 0.125] }
    );
    let object = |pairs: &[(&str, PropertyValue)]| {
        PropertyValue::Object(pairs.iter().map(|(key, value)| ((*key).into(), value.clone())).collect())
    };
    let expected = NodeContext {
        hook: Hook::Scaled,
        scaled_size: size(1280, 720),
        properties: [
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
        ]
        .into_iter()
        .map(|(key, value)| (key.to_owned(), value))
        .collect(),
        source_peak: Some(1000.0),
        target_peak: None,
        bindings: [(
            "MAIN".to_owned(),
            NodeSpec { size: size(320, 180), pixel_format: DisplayPixelFormat::Rgb10a2Unorm, offset: [0.5, -0.25] },
        )]
        .into(),
    };
    assert_eq!(read, expected);
    let output = &*textures.output;
    assert_eq!(
        (output.width, output.height, output.pixel_format, output.offset_x, output.offset_y),
        (1280, 360, FLOW_DISPLAY_FORMAT_RGBA16F, 0.25, -0.5)
    );
    assert_eq!(textures.flow.scratch_count, 2);
    let scratch = textures.scratch[1];
    assert_eq!((scratch.width, scratch.height, scratch.format), (640, 360, FLOW_SCRATCH_FORMAT_RG32F));

    let scaled = r#"{"hook": "scaled", "scaledSize": {"width": 1, "height": 1}"#;
    let failures = [
        (input, format!(r#"{scaled}, "properties": {{"scratch": 3}}}}"#), "3 scratch textures, Flow takes 2"),
        (input, r#"{"hook": "nowhere"}"#.into(), "context: hook"),
        (input, format!(r#"{scaled}, "sourcePeak": "high"}}"#), "context: sourcePeak is not a number"),
        (input, format!(r#"{scaled}, "bindings": {{"MAIN": {{}}}}}}"#), "context: binding MAIN"),
        (input, "[]".into(), "context: not a JSON object"),
        (FlowNodeSpec { pixel_format: 9, ..input }, format!("{scaled}}}"), "pixel format 9"),
        (FlowNodeSpec { width: 0, ..input }, format!("{scaled}}}"), "size 0 × 360"),
    ];
    for (input, context, message) in failures {
        assert_eq!(configure(&node, &input, &context, &mut Textures::new(2)), (FLOW_ERROR_FAILED, message.into()));
    }
    unsafe { node.destroy.unwrap()(node.ctx) };
}

fn encode_reads_the_pass_and_skips_one_missing_a_texture() {
    let RegisteredNode { node, metal4 } =
        registered_node(NodeDescriptor::new(format!("{MODULE_ID}.encode"), Hook::Main));
    // Stand-ins for Metal objects: the node only takes their addresses.
    let objects = [0u64; 6];
    let object = |index: usize| ptr::from_ref(&objects[index]).cast_mut().cast::<c_void>();
    let binding = |index, offset_y, multiplier| FlowMetal4NodeTexture {
        size: size_of::<FlowMetal4NodeTexture>() as u32,
        texture: object(index),
        offset_x: 0.0,
        offset_y,
        multiplier,
    };
    let bindings = [binding(1, 0.0, 1.0), binding(2, 0.5, 1.5)];
    let binding_list: Vec<*const FlowMetal4NodeTexture> = bindings.iter().map(ptr::from_ref).collect();
    let scratch = [object(3), object(4)];
    let mut uniforms = [0xffu8; 256];
    let frame_info: Vec<u8> = (1..=40).collect();
    let pass = FlowMetal4NodePass {
        size: size_of::<FlowMetal4NodePass>() as u32,
        input: object(0),
        input_offset_x: 0.25,
        input_offset_y: 0.0,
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
    };
    let encoder = object(0);
    unsafe { metal4.encode.unwrap()(node.ctx, encoder, &pass) };
    let mut stored = frame_info.clone();
    stored.resize(FrameInfo::LENGTH, 0);
    let at = |index| object(index) as usize;
    assert_eq!(
        SEEN_PASS.lock().unwrap().take(),
        Some(SeenPass {
            input: (at(0), [0.25, 0.0], 2.0),
            bindings: vec![(at(1), [0.0, 0.0], 1.0), (at(2), [0.0, 0.5], 1.5)],
            scratch: vec![at(3), at(4)],
            output: at(5),
            uniform_length: 256,
            uniform_address: 0x1000,
            headroom: 4.0,
            frame_info: stored,
        })
    );

    let missing = [object(3), ptr::null_mut()];
    unsafe { metal4.encode.unwrap()(node.ctx, encoder, &FlowMetal4NodePass { scratch: missing.as_ptr(), ..pass }) };
    let unbound = [binding(1, 0.0, 1.0), FlowMetal4NodeTexture { texture: ptr::null_mut(), ..bindings[1] }];
    let unbound_list: Vec<*const FlowMetal4NodeTexture> = unbound.iter().map(ptr::from_ref).collect();
    unsafe {
        metal4.encode.unwrap()(node.ctx, encoder, &FlowMetal4NodePass { bindings: unbound_list.as_ptr(), ..pass })
    };
    unsafe { metal4.encode.unwrap()(node.ctx, encoder, &FlowMetal4NodePass { output: ptr::null_mut(), ..pass }) };
    assert!(SEEN_PASS.lock().unwrap().is_none());
    unsafe { node.destroy.unwrap()(node.ctx) };
}

/// FrameInfo::LENGTH against FlowFrameInfo in the layout snapshot.
fn frame_info_length_is_the_shader_abis() {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../flow-module-sdk-sys/tests/layout.json");
    let snapshot: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    assert_eq!(snapshot["structs"]["FlowFrameInfo"]["size"].as_u64(), Some(FrameInfo::LENGTH as u64));
}
