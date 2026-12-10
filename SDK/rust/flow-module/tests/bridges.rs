//! The bridges against a fake Flow that keeps what the module registers, in one process without the test harness: the
//! tests share the fake's state, so they run in order.

use flow_module::FlowModule;
use flow_module::sys::*;
use flow_module::*;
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
    str_of(c"subtitles.decoder"),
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
    let mut module =
        flow_module_sys::FlowModule { size: size_of::<flow_module_sys::FlowModule>() as u32, ..Default::default() };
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
    let mut module =
        flow_module_sys::FlowModule { size: size_of::<flow_module_sys::FlowModule>() as u32, ..Default::default() };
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
    let mut module =
        flow_module_sys::FlowModule { size: size_of::<flow_module_sys::FlowModule>() as u32, ..Default::default() };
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
