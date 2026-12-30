//! The Rust example of SDK/conformance/SPEC.md, written with flow-module-sdk; its nodes are nodes.rs's. FlowExternalTests
//! build it with cargo into a .flowmodule bundle and read what SPEC.md records through flow_test_counter and
//! flow_test_text, and count allocations with flow_test_allocations_start and _stop, as for SyntheticModule.c.

mod nodes;

use flow_module_sdk::sys::CVPixelBufferRef;
use flow_module_sdk::*;
use std::cell::RefCell;
use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char, c_void};
use std::ptr::{self, addr_of};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

flow_module!(RustModule);

/// The id its components' ids start with.
const MODULE_ID: &str = "com.example.rust";

fn id(name: &str) -> String {
    format!("{MODULE_ID}.{name}")
}

// MARK: Observation

static COUNTERS: Mutex<Option<HashMap<String, i64>>> = Mutex::new(None);
/// Never freed, as `flow_test_text` returns them.
static TEXTS: Mutex<Option<HashMap<String, &'static CStr>>> = Mutex::new(None);
static DESTROYED: AtomicBool = AtomicBool::new(false);

fn with_counters<R>(body: impl FnOnce(&mut HashMap<String, i64>) -> R) -> R {
    body(COUNTERS.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).get_or_insert_default())
}

/// Also counts in "used_after_destroy" an event after FlowModule.destroy. Allocates only for a new name, so counting in
/// a node's encode passes `flow-module test`'s allocation check.
fn count(name: &str) {
    let late = DESTROYED.load(Ordering::Relaxed);
    with_counters(|counters| {
        for name in [name].into_iter().chain(late.then_some("used_after_destroy")) {
            match counters.get_mut(name) {
                Some(count) => *count += 1,
                None => _ = counters.insert(name.to_owned(), 1),
            }
        }
    });
}

fn store(name: &str, value: i64) {
    with_counters(|counters| counters.insert(name.to_owned(), value));
}

fn store_text(name: &str, text: &str) {
    let text: &'static CStr = Box::leak(CString::new(text.replace('\0', "")).unwrap_or_default().into_boxed_c_str());
    TEXTS.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).get_or_insert_default().insert(name.to_owned(), text);
}

/// # Safety
/// `name` is a C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn flow_test_counter(name: *const c_char) -> i64 {
    let name = unsafe { CStr::from_ptr(name) }.to_string_lossy();
    if let Some((_, value)) = nodes::RECORDED.iter().find(|(recorded, _)| *recorded == name) {
        return value.load(Ordering::Relaxed);
    }
    with_counters(|counters| counters.get(&*name).copied().unwrap_or(0))
}

/// # Safety
/// `name` is a C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn flow_test_text(name: *const c_char) -> *const c_char {
    let name = unsafe { CStr::from_ptr(name) }.to_string_lossy();
    let texts = TEXTS.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    texts.as_ref().and_then(|texts| texts.get(&*name)).map_or(c"".as_ptr(), |text| text.as_ptr())
}

thread_local! {
    /// The registry of the last activation, on the main thread.
    static KEPT_REGISTRY: RefCell<Option<(ComponentRegistry, ModuleHost)>> = const { RefCell::new(None) };
}

#[unsafe(no_mangle)]
pub extern "C" fn flow_test_register_again() -> i32 {
    register_again(|registry, host| registry.register_demuxer(DemuxerFactoryImpl { id: id("late"), host }))
}

#[unsafe(no_mangle)]
pub extern "C" fn flow_test_register_node_again() -> i32 {
    register_again(|registry, _| registry.register_display_node(nodes::ProbeNode::new(id("late"))))
}

/// Registers through the registry of the last activation, as a module that kept it would; the result.
fn register_again(register: impl FnOnce(&ComponentRegistry, ModuleHost) -> Result<(), ModuleError>) -> i32 {
    KEPT_REGISTRY.with_borrow(|kept| match kept {
        Some((registry, host)) => register(registry, *host).map_or_else(|error| error.code.0, |()| 0),
        None => -1,
    })
}

// MARK: Allocations

/// libmalloc's logger, called after every allocation and free in every zone; not public API, as in AllocationCounter.c.
type MallocLogger = unsafe extern "C" fn(u32, usize, usize, usize, usize, u32);

unsafe extern "C" {
    static mut malloc_logger: Option<MallocLogger>;
    fn pthread_threadid_np(thread: *mut c_void, id: *mut u64) -> i32;
}

static COUNTED_THREAD: AtomicU64 = AtomicU64::new(0);
static ALLOCATIONS: AtomicU64 = AtomicU64::new(0);
/// Whether `count_allocation` is the logger.
static COUNTING: AtomicBool = AtomicBool::new(false);

fn thread_id() -> u64 {
    let mut id = 0;
    unsafe { pthread_threadid_np(ptr::null_mut(), &mut id) };
    id
}

/// Runs inside malloc on every thread: must not allocate, lock, or call back into malloc.
unsafe extern "C" fn count_allocation(kind: u32, _: usize, _: usize, _: usize, _: usize, _: u32) {
    // MALLOC_LOG_TYPE_ALLOCATE; realloc logs ALLOCATE | DEALLOCATE.
    if kind & 2 != 0 && thread_id() == COUNTED_THREAD.load(Ordering::Relaxed) {
        ALLOCATIONS.fetch_add(1, Ordering::Relaxed);
    }
}

/// Starts counting the calling thread's allocations; 0, or -1 if another logger is installed.
#[unsafe(no_mangle)]
pub extern "C" fn flow_test_allocations_start() -> i32 {
    let logger = &raw mut malloc_logger;
    if unsafe { logger.read() }.is_some() {
        return -1;
    }
    COUNTED_THREAD.store(thread_id(), Ordering::SeqCst);
    ALLOCATIONS.store(0, Ordering::SeqCst);
    unsafe { logger.write(Some(count_allocation)) };
    COUNTING.store(true, Ordering::SeqCst);
    0
}

/// Stops counting; the allocations since `flow_test_allocations_start`.
#[unsafe(no_mangle)]
pub extern "C" fn flow_test_allocations_stop() -> u64 {
    if COUNTING.swap(false, Ordering::SeqCst) {
        unsafe { (&raw mut malloc_logger).write(None) };
    }
    ALLOCATIONS.load(Ordering::SeqCst)
}

// MARK: Module

struct RustModule {
    host: ModuleHost,
}

impl FlowModule for RustModule {
    const USES: &'static [Capability] = &[
        Capability::MEDIA_SOURCE,
        Capability::MEDIA_DEMUXER,
        Capability::VIDEO_DECODER,
        Capability::AUDIO_DECODER,
        Capability::SUBTITLE_DECODER,
        Capability::DISPLAY_NODE,
        Capability::DISPLAY_NODE_METAL4,
        Capability::DISPLAY_SAMPLER_METAL4,
        Capability::VOCABULARY_PROPERTY,
        Capability::NODE_TYPE,
        Capability::FRAME_NODE,
        Capability::FRAME_NODE_METAL4,
        Capability::FRAME_NODE_WINDOW,
        Capability("x-unknown-to-flow"),
    ];

    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        // The entry point's call: the SDK makes the module there.
        count("entry");
        store("host_capabilities", host.capabilities().count() as i64);
        store_text("module_id", host.module_id());
        if !host.supports(Capability::MEDIA_DEMUXER) {
            return Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks media.demuxer"));
        }
        Ok(Self { host })
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        count("activate");
        KEPT_REGISTRY.set(Some((components.clone(), self.host)));
        self.host.log(LogLevel::Default, "synthetic module activated");
        if let Ok(directory) = self.host.storage_directory() {
            store_text("storage", &directory.to_string_lossy());
        }
        if let Ok(directory) = self.host.resources_directory() {
            store_text("library", &directory.join("Invert.metallib").to_string_lossy());
        }
        let host = self.host;
        registered("source", components.register_media_source(SourceFactory));
        registered("demuxer", components.register_demuxer(DemuxerFactoryImpl { id: id("demuxer"), host }));
        registered("video", components.register_video_decoder(VideoFactory));
        registered("audio", components.register_audio_decoder(AudioFactory));
        registered("subtitle", components.register_subtitle_decoder(SubtitleFactory));
        registered(
            "strength",
            components.register_property(PropertyDescriptor {
                name: id("strength"),
                kind: PropertyKind::Double { default: 40.0, range: Some(0.0..=100.0) },
                savable: true,
                summary: "Strength of the example's nodes, 0 ... 100 (clamped).".into(),
            }),
        );
        registered("inversion", components.register_node_type(nodes::InversionType { host }));
        registered("frame_inversion", components.register_node_type(nodes::FrameInversionType { host }));
        registered("frame_blend", components.register_node_type(nodes::FrameBlendType { host }));
        registered("invert", components.register_display_node(nodes::InvertNode::new(host, id("invert"))));
        registered("probe", components.register_display_node(nodes::ProbeNode::new(id("probe"))));
        registered("sampler", components.register_sampler_node(nodes::SamplerNode::new(host)));
        registered("broken", components.register_display_node(nodes::BrokenNode));
        Ok(())
    }

    fn deactivate(&mut self) {
        count("deactivate");
    }
}

impl Drop for RustModule {
    fn drop(&mut self) {
        count("module_destroy");
        DESTROYED.store(true, Ordering::Relaxed);
    }
}

/// Stores the code `register_<name>` failed with, or 0, and the message of a failure.
fn registered(name: &str, result: Result<(), ModuleError>) {
    store(&format!("register_{name}"), result.as_ref().map_or_else(|error| i64::from(error.code.0), |()| 0));
    if let Err(error) = result {
        store_text("register_failure", &error.message);
    }
}

/// Counts its drop in "factory_destroy".
macro_rules! counted_factory {
    ($name:ty) => {
        impl Drop for $name {
            fn drop(&mut self) {
                count("factory_destroy");
            }
        }
    };
}

// MARK: Media source

struct SourceFactory;
counted_factory!(SourceFactory);

impl MediaSourceFactory for SourceFactory {
    type Product = Source;

    fn id(&self) -> &str {
        "com.example.rust.source"
    }

    fn schemes(&self) -> &[&str] {
        &["test", "TEST2"]
    }

    fn open(&self, url: &str) -> Result<Source, ModuleError> {
        if url == "test://fail" {
            return Err(ModuleError::failed(format!("cannot open {url}")));
        }
        let packets = match url {
            "test://static" => 255,
            "test://long" => 25,
            _ => 4,
        };
        let mut bytes = if url == "test://other" { *b"NOTFLOW!\0" } else { *b"FLOWTEST\0" };
        bytes[8] = packets;
        Ok(Source { bytes, cancelled: AtomicBool::new(false) })
    }
}

struct Source {
    bytes: [u8; 9],
    cancelled: AtomicBool,
}

impl Drop for Source {
    fn drop(&mut self) {
        count("source_destroy");
    }
}

impl MediaSource for Source {
    fn is_seekable(&self) -> bool {
        true
    }

    fn length(&self) -> Option<i64> {
        Some(self.bytes.len() as i64)
    }

    fn read(&self, buffer: &mut [u8], offset: i64) -> Result<usize, ModuleError> {
        if self.cancelled.load(Ordering::Relaxed) {
            return Err(ModuleError::failed("cancelled"));
        }
        let offset = usize::try_from(offset).map_err(|_| ModuleError::failed("negative offset"))?;
        let rest = self.bytes.get(offset..).unwrap_or_default();
        let length = rest.len().min(buffer.len());
        buffer[..length].copy_from_slice(&rest[..length]);
        Ok(length)
    }

    fn cancel(&self) {
        self.cancelled.store(true, Ordering::Relaxed);
        count("source_cancel");
    }
}

// MARK: Demuxer

/// The packet count per track of synthetic media in `source`; `None` for other media.
fn header(source: &HostMediaSource) -> Option<u8> {
    let mut bytes = [0; 9];
    let length = source.read(&mut bytes, 0).ok()?;
    (length == 9 && &bytes[..8] == b"FLOWTEST").then_some(bytes[8])
}

struct DemuxerFactoryImpl {
    id: String,
    host: ModuleHost,
}
counted_factory!(DemuxerFactoryImpl);

impl DemuxerFactory for DemuxerFactoryImpl {
    type Product = SyntheticDemuxer;

    fn id(&self) -> &str {
        &self.id
    }

    fn probe(&self, source: &HostMediaSource) -> ProbeScore {
        if header(source).is_some() { ProbeScore::CERTAIN } else { ProbeScore::UNSUPPORTED }
    }

    fn make(&self, source: HostMediaSource, opener: MediaOpener) -> Result<SyntheticDemuxer, ModuleError> {
        let packets = header(&source).ok_or_else(|| ModuleError::failed("not synthetic media"))?;
        let url = source.url().to_owned();
        if url == "test://opener" {
            use_opener(&opener);
        }
        Ok(SyntheticDemuxer {
            packets_per_track: usize::from(packets),
            broken: url == "test://broken",
            shared: (url == "test://static").then(|| self.host.share_bytes(PacketStorage([0; 12]))),
            host: self.host,
            next: 0,
            read: 0,
            enabled: [false; 3],
            cancelled: Arc::new(AtomicBool::new(false)),
        })
    }
}

/// test://opener: opens test://media and test://fail through the opener, as a playlist would its segments.
fn use_opener(opener: &MediaOpener) {
    if opener.open("test://media").is_ok_and(|opened| header(&opened).is_some()) {
        count("opened");
    }
    if let Err(error) = opener.open("test://fail") {
        count("open_failed");
        store_text("open_failure", &error.message);
    }
}

/// A packet's 4 bytes and 8 of padding; counts its drop in "packet_release".
struct PacketStorage([u8; 12]);

impl AsRef<[u8]> for PacketStorage {
    fn as_ref(&self) -> &[u8] {
        &self.0
    }
}

impl Drop for PacketStorage {
    fn drop(&mut self) {
        count("packet_release");
    }
}

const ASS_HEADER: &str = "[Script Info]\nScriptType: v4.00+\n";

struct SyntheticDemuxer {
    packets_per_track: usize,
    broken: bool,
    /// test://static: the bytes and reference every packet shares.
    shared: Option<SharedBytes>,
    host: ModuleHost,
    next: usize,
    read: usize,
    enabled: [bool; 3],
    cancelled: Arc<AtomicBool>,
}

impl Drop for SyntheticDemuxer {
    fn drop(&mut self) {
        count("demuxer_destroy");
    }
}

impl Demuxer for SyntheticDemuxer {
    fn tracks(&self) -> Vec<Track> {
        let second = Some(MediaTime::new(1, 1));
        let video = VideoFormat {
            codec_tag: Some(0x6674_7374),
            profile: Some(1),
            chroma_bit_depth: Some(8),
            color: ColorInfo {
                primaries: 9,
                transfer: 16,
                matrix: 9,
                range: ColorRange::Full,
                chroma_location: Some(2),
            },
            hdr: Some(HdrMetadata {
                display_primaries: Some([[0.708, 0.292], [0.170, 0.797], [0.131, 0.046], [0.3127, 0.3290]]),
                display_luminance: Some((0.005, 1000.0)),
                max_cll: 1000,
                max_fall: 400,
            }),
            geometry: FrameGeometry { rotation: 90, mirrored: true, pixel_aspect_ratio: Rational::new(4, 3) },
            frame_rate: Some(Rational::new(25, 1)),
            reorder_depth: Some(1),
            extradata: vec![1, 2, 3, 4],
            ..VideoFormat::new("flowtest", PixelSize { width: 64, height: 48 })
        };
        let audio = AudioFormat {
            channel_mask: Some(3),
            block_align: Some(8),
            extradata: vec![1, 2, 3, 4],
            ..AudioFormat::new("flowtest-pcm", 48_000, 2)
        };
        let subtitle = SubtitleFormat {
            size: Some(PixelSize { width: 640, height: 480 }),
            extradata: ASS_HEADER.as_bytes().to_vec(),
            ..SubtitleFormat::new("flowtest-ass")
        };
        vec![
            Track {
                duration: second,
                is_default: true,
                language: Some("en".into()),
                title: Some("Synthetic".into()),
                ..Track::new(0, TrackFormat::Video(video))
            },
            Track { duration: second, ..Track::new(1, TrackFormat::Audio(audio)) },
            Track { duration: second, ..Track::new(2, TrackFormat::Subtitle(subtitle)) },
        ]
    }

    fn attachments(&self) -> Vec<Attachment> {
        vec![Attachment { name: "font.ttf".into(), mime_type: Some("font/ttf".into()), data: b"ttf".to_vec() }]
    }

    fn canceller(&self) -> Option<Canceller> {
        let cancelled = Arc::clone(&self.cancelled);
        Some(Box::new(move || {
            cancelled.store(true, Ordering::Relaxed);
            count("demuxer_cancel");
        }))
    }

    fn set_enabled_tracks(&mut self, indices: &[i32]) {
        self.enabled = [false; 3];
        for index in indices {
            if let Some(enabled) = usize::try_from(*index).ok().and_then(|index| self.enabled.get_mut(index)) {
                *enabled = true;
            }
        }
        count("enabled_tracks");
    }

    fn read_packet(&mut self) -> Result<Option<Packet>, ModuleError> {
        if self.cancelled.load(Ordering::Relaxed) {
            return Err(ModuleError::failed("cancelled"));
        }
        if self.broken && self.read == 2 {
            return Err(ModuleError::failed("broken stream"));
        }
        loop {
            if self.next >= self.packets_per_track * 3 {
                return Ok(None);
            }
            let (index, track) = (self.next / 3, self.next % 3);
            self.next += 1;
            if !self.enabled[track] {
                continue;
            }
            let bytes = match &self.shared {
                Some(shared) => shared.clone(),
                None => self.host.share_bytes(PacketStorage([index as u8, track as u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])),
            };
            let mut packet = Packet::new(track as i32, bytes, 8);
            let time = MediaTime::new(index as i64, 25);
            packet.pts = Some(time);
            packet.dts = Some(time);
            packet.duration = Some(MediaTime::new(1, 25));
            packet.is_keyframe = true;
            packet.trim.start = if track == 1 && index == 0 { 2 } else { 0 };
            self.read += 1;
            return Ok(Some(packet));
        }
    }

    fn seek(&mut self, time: MediaTime, _mode: SeekMode) -> Result<(), ModuleError> {
        let index = time.value * 25 / i64::from(time.timescale);
        if index > self.packets_per_track as i64 {
            return Err(ModuleError::failed("seek past the end"));
        }
        self.next = index.max(0) as usize * 3;
        Ok(())
    }
}

// MARK: Video decoder

#[repr(C)]
struct Opaque([u8; 0]);

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    static kCFTypeDictionaryKeyCallBacks: Opaque;
    static kCFTypeDictionaryValueCallBacks: Opaque;
    fn CFDictionaryCreate(
        allocator: *const c_void,
        keys: *const *const c_void,
        values: *const *const c_void,
        count: isize,
        key_callbacks: *const Opaque,
        value_callbacks: *const Opaque,
    ) -> *const c_void;
    fn CFRelease(object: *const c_void);
}

#[link(name = "CoreVideo", kind = "framework")]
unsafe extern "C" {
    static kCVPixelBufferIOSurfacePropertiesKey: *const c_void;
    fn CVPixelBufferCreate(
        allocator: *const c_void,
        width: usize,
        height: usize,
        format: u32,
        attributes: *const c_void,
        buffer: *mut CVPixelBufferRef,
    ) -> i32;
    fn CVPixelBufferLockBaseAddress(buffer: CVPixelBufferRef, flags: u64) -> i32;
    fn CVPixelBufferUnlockBaseAddress(buffer: CVPixelBufferRef, flags: u64) -> i32;
    fn CVPixelBufferGetBaseAddressOfPlane(buffer: CVPixelBufferRef, plane: usize) -> *mut c_void;
}

/// An IOSurface-backed NV12 buffer of `size` whose first luma byte is `first`.
fn make_pixel_buffer(size: PixelSize, first: u8) -> Option<PixelBuffer> {
    unsafe {
        let callbacks = (addr_of!(kCFTypeDictionaryKeyCallBacks), addr_of!(kCFTypeDictionaryValueCallBacks));
        let surface = CFDictionaryCreate(ptr::null(), ptr::null(), ptr::null(), 0, callbacks.0, callbacks.1);
        let keys = [kCVPixelBufferIOSurfacePropertiesKey];
        let attributes =
            CFDictionaryCreate(ptr::null(), keys.as_ptr(), [surface].as_ptr(), 1, callbacks.0, callbacks.1);
        let mut raw = ptr::null_mut();
        let width = usize::try_from(size.width).unwrap_or(0);
        let height = usize::try_from(size.height).unwrap_or(0);
        CVPixelBufferCreate(ptr::null(), width, height, VideoPixelFormat::NV12.0, attributes, &mut raw);
        CFRelease(attributes);
        CFRelease(surface);
        let buffer = PixelBuffer::from_create_rule(raw)?;
        CVPixelBufferLockBaseAddress(buffer.as_ptr(), 0);
        CVPixelBufferGetBaseAddressOfPlane(buffer.as_ptr(), 0).cast::<u8>().write(first);
        CVPixelBufferUnlockBaseAddress(buffer.as_ptr(), 0);
        Some(buffer)
    }
}

struct VideoFactory;
counted_factory!(VideoFactory);

impl VideoDecoderFactory for VideoFactory {
    type Product = VideoDecoderImpl;

    fn id(&self) -> &str {
        "com.example.rust.video"
    }

    fn support(&self, format: &VideoFormat, accepting: &[VideoPixelFormat]) -> DecoderSupport {
        if format.codec != "flowtest" && format.codec != "flowtest-bad" {
            DecoderSupport::None("only flowtest".into())
        } else if !accepting.contains(&VideoPixelFormat::NV12) {
            DecoderSupport::None("NV12 is not accepted".into())
        } else {
            DecoderSupport::Software
        }
    }

    fn make(&self, configuration: VideoDecoderConfiguration, sink: FrameSink) -> Result<VideoDecoderImpl, ModuleError> {
        if !configuration.accepting.contains(&VideoPixelFormat::NV12) {
            return Err(ModuleError::failed("NV12 is not accepted"));
        }
        store("held_frames", configuration.held_frames as i64);
        if configuration.background {
            count("background");
        }
        // flowtest-bad: a layout the display never accepts, which Flow must refuse.
        let output_format = if configuration.format.codec == "flowtest-bad" {
            VideoPixelFormat(0x4247_5241)
        } else {
            VideoPixelFormat::NV12
        };
        Ok(VideoDecoderImpl { sink, size: configuration.format.size, output_format, held: None })
    }
}

/// Holds back one frame, as a decoder that reorders does, with its packet's bytes.
struct VideoDecoderImpl {
    sink: FrameSink,
    size: PixelSize,
    output_format: VideoPixelFormat,
    held: Option<(VideoFrame, Option<SharedBytes>)>,
}

impl Drop for VideoDecoderImpl {
    fn drop(&mut self) {
        count("video_destroy");
    }
}

impl VideoDecoderImpl {
    fn push_held(&mut self) {
        if let Some((frame, _bytes)) = self.held.take() {
            self.sink.push(&frame);
        }
    }
}

impl VideoDecoder for VideoDecoderImpl {
    fn output_format(&self) -> VideoPixelFormat {
        self.output_format
    }

    fn output_delay(&self) -> usize {
        1
    }

    fn decode(&mut self, packet: &Packet) -> Result<(), ModuleError> {
        let first = packet.bytes().first().copied().unwrap_or(0);
        match first {
            b'E' => return Err(ModuleError::failed("corrupt packet")),
            b'R' => return Err(ModuleError::new(ErrorCode::RESET_REQUIRED, "lost the session")),
            _ if packet.is_discardable => return Ok(()),
            _ => {}
        }
        let pixel_buffer = make_pixel_buffer(self.size, first).ok_or_else(|| ModuleError::failed("no pixel buffer"))?;
        self.push_held();
        let frame = VideoFrame {
            pixel_buffer,
            pts: packet.pts.unwrap_or(MediaTime::ZERO),
            duration: packet.duration,
            color: ColorInfo {
                primaries: 9,
                transfer: 16,
                matrix: 9,
                range: ColorRange::Full,
                chroma_location: Some(2),
            },
            geometry: FrameGeometry { rotation: 90, mirrored: true, pixel_aspect_ratio: Rational::new(4, 3) },
            generation: packet.generation,
        };
        self.held = Some((frame, packet.retain_bytes()));
        Ok(())
    }

    fn drain(&mut self) -> Result<(), ModuleError> {
        self.push_held();
        Ok(())
    }

    fn flush(&mut self) {
        self.held = None;
        count("video_flush");
    }
}

// MARK: Audio decoder

struct AudioFactory;
counted_factory!(AudioFactory);

impl AudioDecoderFactory for AudioFactory {
    type Product = AudioDecoderImpl;

    fn id(&self) -> &str {
        "com.example.rust.audio"
    }

    fn support(&self, format: &AudioFormat) -> DecoderSupport {
        if format.codec == "flowtest-pcm" {
            DecoderSupport::Software
        } else {
            DecoderSupport::None("only flowtest-pcm".into())
        }
    }

    fn make(&self, _format: AudioFormat, output: PcmFormat) -> Result<AudioDecoderImpl, ModuleError> {
        let channels = usize::try_from(output.channel_count).ok().filter(|channels| (1..=8).contains(channels));
        let channels = channels.ok_or_else(|| ModuleError::failed("1 to 8 channels"))?;
        Ok(AudioDecoderImpl { channels })
    }

    fn passthrough_format(&self, format: &AudioFormat) -> Option<PcmFormat> {
        (format.codec == "eac3").then(|| PcmFormat {
            sample_rate: 192_000,
            channel_count: 2,
            passthrough: Some("eac3".into()),
        })
    }
}

struct AudioDecoderImpl {
    channels: usize,
}

impl Drop for AudioDecoderImpl {
    fn drop(&mut self) {
        count("audio_destroy");
    }
}

impl AudioDecoder for AudioDecoderImpl {
    /// Four frames of `bytes[0] / 255` per packet, less its start trim.
    fn decode(&mut self, packet: &Packet, pcm: &PcmSink) -> Result<(), ModuleError> {
        let first = packet.bytes().first().copied().unwrap_or(0);
        if first == b'E' {
            return Err(ModuleError::failed("corrupt packet"));
        }
        if packet.is_discardable {
            return Ok(());
        }
        let frames = 4 - packet.trim.start.clamp(0, 4) as usize;
        let samples = [f32::from(first) / 255.0; 4 * 8];
        pcm.write(&samples[..frames * self.channels], packet.pts);
        Ok(())
    }

    fn drain(&mut self, pcm: &PcmSink) -> Result<(), ModuleError> {
        pcm.write(&[0.0; 8][..self.channels], None);
        Ok(())
    }

    fn flush(&mut self) {}
}

// MARK: Subtitle decoder

struct SubtitleFactory;
counted_factory!(SubtitleFactory);

impl SubtitleDecoderFactory for SubtitleFactory {
    type Product = SubtitleDecoderImpl;

    fn id(&self) -> &str {
        "com.example.rust.subtitle"
    }

    fn support(&self, format: &SubtitleFormat) -> DecoderSupport {
        match format.codec.as_str() {
            "flowtest-ass" | "flowtest-bitmap" => DecoderSupport::Software,
            _ => DecoderSupport::None("only flowtest-ass and flowtest-bitmap".into()),
        }
    }

    fn make(&self, format: SubtitleFormat) -> Result<SubtitleDecoderImpl, ModuleError> {
        Ok(SubtitleDecoderImpl {
            kind: if format.codec == "flowtest-bitmap" { SubtitleKind::Bitmap } else { SubtitleKind::Ass },
        })
    }
}

struct SubtitleDecoderImpl {
    kind: SubtitleKind,
}

impl Drop for SubtitleDecoderImpl {
    fn drop(&mut self) {
        count("subtitle_destroy");
    }
}

const BITMAP_PIXELS: [u8; 16] = [255, 255, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255, 255];

impl SubtitleDecoder for SubtitleDecoderImpl {
    fn kind(&self) -> SubtitleKind {
        self.kind
    }

    fn ass_header(&self) -> Option<String> {
        (self.kind == SubtitleKind::Ass).then(|| ASS_HEADER.into())
    }

    fn decode(&mut self, packet: &Packet, events: &SubtitleEventSink) -> Result<(), ModuleError> {
        if packet.bytes().first() == Some(&b'E') {
            return Err(ModuleError::failed("corrupt packet"));
        }
        let pts = packet.pts.unwrap_or(MediaTime::ZERO);
        match self.kind {
            SubtitleKind::Ass => {
                events.add_ass(&AssEvent { pts, duration: packet.duration, line: "0,0,Default,,0,0,0,,Synthetic" })
            }
            SubtitleKind::Bitmap => events.add_bitmap(&BitmapEvent {
                pts,
                duration: None,
                canvas_size: PixelSize { width: 640, height: 480 },
                rects: &[BitmapRect {
                    frame: PixelRect { x: 10, y: 20, width: 2, height: 2 },
                    stride: 8,
                    pixels: &BITMAP_PIXELS,
                }],
            }),
        }
        Ok(())
    }

    fn flush(&mut self) {}
}
