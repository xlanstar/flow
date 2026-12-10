//! The bridges as Flow calls them, through `testing::TestHost`.

use flow_module_sdk::testing::{PcmWrite, SubtitleBitmap, SubtitleEvent, TestHost};
use flow_module_sdk::*;
use std::cell::RefCell;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex};

const MODULE_ID: &str = "com.example.test";

fn load<M: FlowModule>() -> TestHost {
    TestHost::builder().module_id(MODULE_ID).load::<M>().unwrap()
}

fn messages(host: &TestHost) -> Vec<String> {
    host.logs().into_iter().map(|entry| entry.message).collect()
}

// MARK: Hello: a component of each kind, with the default USES

struct Hello(ModuleHost);

impl FlowModule for Hello {
    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        Ok(Self(host))
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        let host = self.0;
        host.log(LogLevel::Info, "activated");
        components.register_media_source(Sources { id: host.component_id("failing"), host, fails: true })?;
        components.register_media_source(Sources { id: host.component_id("source"), host, fails: false })?;
        components.register_demuxer(Demuxers { id: host.component_id("demuxer"), host })?;
        components.register_video_decoder(Videos(host.component_id("video")))?;
        components.register_audio_decoder(Audios(host.component_id("audio")))?;
        components.register_subtitle_decoder(Subtitles(host.component_id("subtitle")))?;
        components.register_display_node(Plain(host.component_id("plain")))
    }
}

struct Sources {
    id: String,
    host: ModuleHost,
    fails: bool,
}

impl Drop for Sources {
    fn drop(&mut self) {
        self.host.log(LogLevel::Debug, &format!("dropped {}", self.id));
    }
}

impl MediaSourceFactory for Sources {
    type Product = Bytes;

    fn id(&self) -> &str {
        &self.id
    }

    fn schemes(&self) -> &[&str] {
        if self.fails { &["hello", "fail"] } else { &["hello"] }
    }

    fn open(&self, url: &str) -> Result<Bytes, ModuleError> {
        if self.fails {
            return Err(ModuleError::failed(format!("cannot open {url}")));
        }
        let redirected = url.ends_with("redirect").then(|| "hello://redirected".to_owned());
        Ok(Bytes { bytes: b"hello".to_vec(), redirected })
    }
}

struct Bytes {
    bytes: Vec<u8>,
    redirected: Option<String>,
}

impl MediaSource for Bytes {
    fn url(&self) -> Option<&str> {
        self.redirected.as_deref()
    }

    fn is_seekable(&self) -> bool {
        true
    }

    fn length(&self) -> Option<i64> {
        Some(self.bytes.len() as i64)
    }

    fn read(&self, buffer: &mut [u8], offset: i64) -> Result<usize, ModuleError> {
        let rest = usize::try_from(offset).ok().and_then(|offset| self.bytes.get(offset..)).unwrap_or_default();
        let count = rest.len().min(buffer.len());
        buffer[..count].copy_from_slice(&rest[..count]);
        Ok(count)
    }
}

fn starts_with_hello(source: &HostMediaSource) -> bool {
    let mut bytes = [0; 5];
    source.read(&mut bytes, 0).is_ok_and(|count| count == 5 && &bytes == b"hello")
}

struct Demuxers {
    id: String,
    host: ModuleHost,
}

impl DemuxerFactory for Demuxers {
    type Product = HelloDemuxer;

    fn id(&self) -> &str {
        &self.id
    }

    fn probe(&self, source: &HostMediaSource) -> ProbeScore {
        if starts_with_hello(source) { ProbeScore::CERTAIN } else { ProbeScore::UNSUPPORTED }
    }

    fn make(&self, source: HostMediaSource, opener: MediaOpener) -> Result<HelloDemuxer, ModuleError> {
        assert!(source.url() != "hello://panic", "boom");
        let other = opener.open("hello://other")?;
        self.host.log(LogLevel::Info, &format!("opened {}: {}", other.url(), starts_with_hello(&other)));
        Ok(HelloDemuxer { kept: Some((source, opener, other)), host: self.host, read: false })
    }
}

/// What a demuxer kept after it was destroyed: its source, opener, and a source it opened, which outlives it.
static KEPT_BY_DEMUXER: Mutex<Option<(HostMediaSource, MediaOpener, HostMediaSource)>> = Mutex::new(None);

struct HelloDemuxer {
    kept: Option<(HostMediaSource, MediaOpener, HostMediaSource)>,
    host: ModuleHost,
    read: bool,
}

impl Drop for HelloDemuxer {
    fn drop(&mut self) {
        *KEPT_BY_DEMUXER.lock().unwrap() = self.kept.take();
    }
}

impl Demuxer for HelloDemuxer {
    fn tracks(&self) -> Vec<Track> {
        vec![
            Track {
                language: Some("en".into()),
                ..Track::new(0, TrackFormat::Video(VideoFormat::new("hello", PixelSize { width: 2, height: 2 })))
            },
            Track::new(1, TrackFormat::Audio(AudioFormat::new("hello", 48_000, 2))),
            Track::new(2, TrackFormat::Subtitle(SubtitleFormat::new("hello"))),
        ]
    }

    fn attachments(&self) -> Vec<Attachment> {
        vec![Attachment { name: "font.ttf".into(), mime_type: None, data: b"ttf".to_vec() }]
    }

    fn canceller(&self) -> Option<Canceller> {
        let host = self.host;
        Some(Box::new(move || host.log(LogLevel::Info, "cancelled")))
    }

    fn set_enabled_tracks(&mut self, indices: &[i32]) {
        self.host.log(LogLevel::Info, &format!("enabled {indices:?}"));
    }

    fn read_packet(&mut self) -> Result<Option<Packet>, ModuleError> {
        if std::mem::replace(&mut self.read, true) {
            return Ok(None);
        }
        let mut packet = Packet::new(0, self.host.share_bytes(vec![1, 2, 3, 4, 0, 0, 0, 0, 0, 0, 0, 0]), 8);
        packet.pts = Some(MediaTime::new(1, 25));
        Ok(Some(packet))
    }

    fn seek(&mut self, _time: MediaTime, _mode: SeekMode) -> Result<(), ModuleError> {
        Err(std::io::Error::other("no seeking").into())
    }
}

struct Videos(String);

/// The sink a video decoder kept after it was destroyed.
static KEPT_BY_VIDEO: Mutex<Option<Arc<FrameSink>>> = Mutex::new(None);

impl VideoDecoderFactory for Videos {
    type Product = HelloVideo;

    fn id(&self) -> &str {
        &self.0
    }

    fn support(&self, format: &VideoFormat, accepting: &[VideoPixelFormat]) -> DecoderSupport {
        if format.codec == "hello" && accepting.contains(&VideoPixelFormat::NV12) {
            DecoderSupport::Software
        } else {
            DecoderSupport::None("only hello in NV12".into())
        }
    }

    fn make(&self, configuration: VideoDecoderConfiguration, sink: FrameSink) -> Result<HelloVideo, ModuleError> {
        Ok(HelloVideo { sink: Arc::new(sink), size: configuration.format.size })
    }
}

struct HelloVideo {
    sink: Arc<FrameSink>,
    size: PixelSize,
}

impl Drop for HelloVideo {
    fn drop(&mut self) {
        *KEPT_BY_VIDEO.lock().unwrap() = Some(self.sink.clone());
    }
}

#[link(name = "CoreVideo", kind = "framework")]
unsafe extern "C" {
    fn CVPixelBufferCreate(
        allocator: *const std::ffi::c_void,
        width: usize,
        height: usize,
        format: u32,
        attributes: *const std::ffi::c_void,
        buffer: *mut sys::CVPixelBufferRef,
    ) -> i32;
}

fn pixel_buffer(size: PixelSize) -> PixelBuffer {
    let mut raw = std::ptr::null_mut();
    let (width, height) = (size.width as usize, size.height as usize);
    unsafe {
        CVPixelBufferCreate(std::ptr::null(), width, height, VideoPixelFormat::NV12.0, std::ptr::null(), &mut raw)
    };
    unsafe { PixelBuffer::from_create_rule(raw) }.unwrap()
}

fn frame(size: PixelSize, pts: MediaTime) -> VideoFrame {
    VideoFrame {
        pixel_buffer: pixel_buffer(size),
        pts,
        duration: None,
        color: ColorInfo::default(),
        geometry: FrameGeometry::default(),
        generation: 0,
    }
}

impl VideoDecoder for HelloVideo {
    fn output_format(&self) -> VideoPixelFormat {
        VideoPixelFormat::NV12
    }

    fn output_delay(&self) -> usize {
        0
    }

    fn decode(&mut self, packet: &Packet) -> Result<(), ModuleError> {
        self.sink.push(&frame(self.size, packet.pts.unwrap_or(MediaTime::ZERO)));
        self.sink.frames_in_flight_did_decrease();
        Ok(())
    }

    fn drain(&mut self) -> Result<(), ModuleError> {
        Ok(())
    }

    fn flush(&mut self) {}
}

struct Audios(String);

impl AudioDecoderFactory for Audios {
    type Product = HelloAudio;

    fn id(&self) -> &str {
        &self.0
    }

    fn support(&self, format: &AudioFormat) -> DecoderSupport {
        if format.codec == "hello" { DecoderSupport::Software } else { DecoderSupport::None("only hello".into()) }
    }

    fn make(&self, _format: AudioFormat, output: PcmFormat) -> Result<HelloAudio, ModuleError> {
        Ok(HelloAudio { channels: output.channel_count as usize, kept: Vec::new() })
    }

    fn passthrough_format(&self, format: &AudioFormat) -> Option<PcmFormat> {
        (format.codec == "eac3").then(|| PcmFormat {
            sample_rate: 192_000,
            channel_count: 2,
            passthrough: Some("eac3".into()),
        })
    }
}

/// Writes each packet's first byte to every channel, keeping the packet's bytes.
struct HelloAudio {
    channels: usize,
    kept: Vec<SharedBytes>,
}

impl AudioDecoder for HelloAudio {
    fn decode(&mut self, packet: &Packet, pcm: &PcmSink) -> Result<(), ModuleError> {
        pcm.write(&vec![f32::from(packet.bytes()[0]); self.channels], packet.pts);
        self.kept.extend(packet.retain_bytes());
        Ok(())
    }

    fn drain(&mut self, pcm: &PcmSink) -> Result<(), ModuleError> {
        pcm.write(&vec![0.0; self.channels], None);
        Ok(())
    }

    fn flush(&mut self) {}
}

struct Subtitles(String);

impl SubtitleDecoderFactory for Subtitles {
    type Product = HelloSubtitles;

    fn id(&self) -> &str {
        &self.0
    }

    fn support(&self, format: &SubtitleFormat) -> DecoderSupport {
        if format.codec.starts_with("hello") { DecoderSupport::Hardware } else { DecoderSupport::None("no".into()) }
    }

    fn make(&self, format: SubtitleFormat) -> Result<HelloSubtitles, ModuleError> {
        let kind = if format.codec == "hello-bitmap" { SubtitleKind::Bitmap } else { SubtitleKind::Ass };
        Ok(HelloSubtitles(kind))
    }
}

struct HelloSubtitles(SubtitleKind);

const PIXELS: [u8; 8] = [255, 255, 255, 255, 0, 0, 0, 255];

impl SubtitleDecoder for HelloSubtitles {
    fn kind(&self) -> SubtitleKind {
        self.0
    }

    fn ass_header(&self) -> Option<String> {
        (self.0 == SubtitleKind::Ass).then(|| "[Script Info]".into())
    }

    fn decode(&mut self, packet: &Packet, events: &SubtitleEventSink) -> Result<(), ModuleError> {
        let pts = packet.pts.unwrap_or(MediaTime::ZERO);
        match self.0 {
            SubtitleKind::Ass => events.add_ass(&AssEvent { pts, duration: None, line: "0,0,Default,,0,0,0,,Hi" }),
            SubtitleKind::Bitmap => events.add_bitmap(&BitmapEvent {
                pts,
                duration: Some(MediaTime::new(1, 1)),
                canvas_size: PixelSize { width: 640, height: 480 },
                rects: &[BitmapRect {
                    frame: PixelRect { x: 1, y: 2, width: 2, height: 1 },
                    stride: 8,
                    pixels: &PIXELS,
                }],
            }),
        }
        Ok(())
    }

    fn flush(&mut self) {}
}

struct Plain(String);

impl ShaderNode for Plain {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor::new(self.0.clone(), Hook::Main)
    }

    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        Ok((*input).into())
    }
}

impl Metal4ShaderNode for Plain {
    fn prepare(&self, _device: &objc2::runtime::ProtocolObject<dyn objc2_metal::MTLDevice>) -> Result<(), ModuleError> {
        Ok(())
    }

    fn encode(
        &self,
        _encoder: &objc2::runtime::ProtocolObject<dyn objc2_metal::MTL4ComputeCommandEncoder>,
        _pass: Metal4NodePass<'_>,
    ) {
    }
}

// MARK: Module

#[test]
fn uses_default_to_every_capability_and_each_kind_registers() {
    let host = load::<Hello>();
    assert_eq!(host.uses(), Capability::ALL);
    host.activate().unwrap();
    assert!(host.is_active());
    let ids: Vec<String> = host.media_sources().iter().map(|factory| factory.id.clone()).collect();
    assert_eq!(ids, ["com.example.test.failing", "com.example.test.source"]);
    assert_eq!(host.media_source("failing").unwrap().schemes, ["hello", "fail"]);
    assert_eq!(host.demuxers()[0].id, "com.example.test.demuxer");
    assert!(host.video_decoder("video").is_some() && host.audio_decoder("audio").is_some());
    assert!(host.subtitle_decoder("subtitle").is_some() && host.display_node("plain").is_some());
    assert!(host.display_node("missing").is_none());
    assert!(messages(&host).contains(&"activated".to_owned()));
}

#[test]
fn retire_destroys_the_module_once_everything_is_released() {
    let host = load::<Hello>();
    host.activate().unwrap();
    let factory = host.media_source("source").unwrap();
    host.retire();
    assert!(!host.is_active() && host.media_sources().is_empty());
    assert!(messages(&host).contains(&"dropped com.example.test.failing".to_owned()));
    assert!(!host.is_destroyed(), "a factory is still held");
    drop(factory);
    assert!(host.is_destroyed());
    assert_eq!(host.live_references(), 0);
    assert_eq!(host.activate(), Err(ModuleError::failed("the module is retired")));
}

struct Incompatible;

impl FlowModule for Incompatible {
    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        if host.supports(Capability("x-test")) {
            Ok(Self)
        } else {
            Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks x-test"))
        }
    }

    fn activate(&mut self, _components: &ComponentRegistry) -> Result<(), ModuleError> {
        Ok(())
    }
}

#[test]
fn entry_fails_with_the_modules_error() {
    let error = TestHost::builder().module_id(MODULE_ID).load::<Incompatible>().err().unwrap();
    assert_eq!(error, ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks x-test"));
    assert_eq!(error.to_string(), "Flow lacks x-test (incompatible)");
    let with = TestHost::builder().module_id(MODULE_ID).capabilities(&[Capability("x-test")]).load::<Incompatible>();
    assert!(with.is_ok());
}

#[test]
fn errors_print_their_code() {
    assert_eq!(format!("{:?}", ErrorCode::RESET_REQUIRED), "RESET_REQUIRED");
    assert_eq!(format!("{:?}", ErrorCode(-9)), "ErrorCode(-9)");
    assert_eq!(ModuleError::new(ErrorCode::RESET_REQUIRED, "lost").to_string(), "lost (reset_required)");
    assert_eq!(ModuleError::new(ErrorCode(-9), "odd").to_string(), "odd (-9)");
}

/// Registers what Flow refuses, logging each refusal; keeps the registry, as a module may.
struct Refused(ModuleHost);

thread_local! {
    static KEPT_REGISTRY: RefCell<Option<(ComponentRegistry, ModuleHost)>> = const { RefCell::new(None) };
}

impl FlowModule for Refused {
    const USES: &'static [Capability] = &[Capability::MEDIA_SOURCE, Capability::VIDEO_DECODER];

    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        Ok(Self(host))
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        let host = self.0;
        let source = |id: &str| Sources { id: id.into(), host, fails: false };
        let results = [
            components.register_media_source(source("com.example.other.source")),
            components.register_media_source(source("")),
            components.register_demuxer(Demuxers { id: host.component_id("demuxer"), host }),
            components.register_video_decoder(Videos(host.component_id("video"))),
        ];
        for result in results {
            host.log(LogLevel::Error, &result.unwrap_err().to_string());
        }
        KEPT_REGISTRY.set(Some((components.clone(), host)));
        Ok(())
    }
}

#[test]
fn refusals_say_how_to_fix_them() {
    let host =
        TestHost::builder().module_id(MODULE_ID).capabilities(&[Capability::MEDIA_SOURCE, Capability::MEDIA_DEMUXER]);
    let host = host.load::<Refused>().unwrap();
    host.activate().unwrap();
    let refusals: Vec<String> =
        host.logs().into_iter().filter(|entry| entry.level == LogLevel::Error).map(|entry| entry.message).collect();
    assert_eq!(
        refusals,
        [
            r#"component id "com.example.other.source" must start with "com.example.test." (the manifest's id and a dot) (failed)"#,
            "a component without an id (failed)",
            "media.demuxer is not in the module's uses; add it (C: FlowModule.uses, Swift: uses, Rust: USES) (incompatible)",
            "Flow lacks video.decoder (incompatible)",
        ]
    );
    let dropped = messages(&host).iter().filter(|message| message.starts_with("dropped")).count();
    assert_eq!(dropped, 2, "the refused media sources");
    host.deactivate();
    let late = KEPT_REGISTRY.with_borrow(|kept| {
        let (registry, host) = kept.as_ref().unwrap();
        registry.register_media_source(Sources { id: format!("{MODULE_ID}.late"), host: *host, fails: false })
    });
    assert_eq!(late, Err(ModuleError::new(ErrorCode::REVOKED, "the module is deactivated")));
}

/// Names its source with a fixed id, as a module whose manifest changed would.
struct FixedID(ModuleHost);

impl FlowModule for FixedID {
    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        Ok(Self(host))
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        let host = self.0;
        components.register_media_source(Sources { id: "com.example.test.source".into(), host, fails: false })
    }
}

#[test]
fn activation_fails_when_the_manifest_and_the_ids_disagree() {
    let host = TestHost::builder().module_id("com.example.renamed").load::<FixedID>().unwrap();
    let message = r#"component id "com.example.test.source" must start with "com.example.renamed." (the manifest's id and a dot)"#;
    assert_eq!(host.activate(), Err(ModuleError::failed(message)));
    assert!(!host.is_active() && host.media_sources().is_empty());
}

// MARK: Media

#[test]
fn open_picks_sources_by_scheme_and_tries_the_next() {
    let host = load::<Hello>();
    host.activate().unwrap();
    let source = host.open("HELLO://world").unwrap();
    assert_eq!(source.url(), "HELLO://world");
    let mut bytes = [0; 8];
    assert_eq!(source.read(&mut bytes, 0), Ok(5));
    assert_eq!(&bytes[..5], b"hello");
    assert_eq!((source.is_seekable(), source.length()), (true, Some(5)));
    assert_eq!(host.open("hello://redirect").unwrap().url(), "hello://redirected");
    assert_eq!(host.open("fail://x").err(), Some(ModuleError::failed("cannot open fail://x")));
    assert_eq!(host.open("ftp://x").err(), Some(ModuleError::failed("no media source for ftp:")));
}

/// The only test that makes `HelloDemuxer`s, which leave what they kept in a static.
#[test]
fn demuxers_read_sources_open_urls_and_lose_them_when_destroyed() {
    let host = load::<Hello>();
    host.activate().unwrap();
    let factory = host.demuxer("demuxer").unwrap();
    let source = host.open("hello://world").unwrap();
    assert_eq!(factory.probe(&source), ProbeScore::CERTAIN);
    let empty = Bytes { bytes: Vec::new(), redirected: None };
    assert_eq!(factory.probe(&empty), ProbeScore::UNSUPPORTED);

    let mut demuxer = factory.make(source).unwrap();
    assert!(messages(&host).contains(&"opened hello://other: true".to_owned()));
    let video = VideoFormat::new("hello", PixelSize { width: 2, height: 2 });
    assert_eq!(demuxer.tracks()[0], Track { language: Some("en".into()), ..Track::new(0, TrackFormat::Video(video)) });
    assert_eq!(demuxer.tracks()[2], Track::new(2, TrackFormat::Subtitle(SubtitleFormat::new("hello"))));
    assert_eq!(demuxer.attachments()[0].name, "font.ttf");
    demuxer.set_enabled_tracks(&[0, 2]);
    assert!(messages(&host).contains(&"enabled [0, 2]".to_owned()));

    let packet = demuxer.read_packet().unwrap().unwrap();
    assert_eq!((packet.bytes(), packet.padding(), packet.pts), (&[1, 2, 3, 4][..], 8, Some(MediaTime::new(1, 25))));
    assert_eq!(host.live_references(), 1);
    drop(packet);
    assert_eq!(host.live_references(), 0);
    assert!(demuxer.read_packet().unwrap().is_none());
    assert_eq!(demuxer.seek(MediaTime::ZERO, SeekMode::Keyframe), Err(ModuleError::failed("no seeking")));
    demuxer.cancel();
    assert!(messages(&host).contains(&"cancelled".to_owned()));

    drop(demuxer);
    let (source, opener, opened) = KEPT_BY_DEMUXER.lock().unwrap().take().unwrap();
    let revoked = ModuleError::new(ErrorCode::REVOKED, "the component it was passed to is destroyed");
    assert_eq!(source.read(&mut [0; 4], 0), Err(revoked.clone()));
    assert_eq!(opened.read(&mut [0; 4], 0), Ok(4));
    assert_eq!(opener.open("hello://world").err(), Some(revoked));
    assert_eq!((source.length(), source.is_seekable()), (None, false));
    assert_eq!(source.url(), "hello://world");
}

#[test]
fn a_panic_fails_the_call() {
    let host = load::<Hello>();
    host.activate().unwrap();
    let source = host.open("hello://panic").unwrap();
    assert_eq!(host.demuxer("demuxer").unwrap().make(source).err(), Some(ModuleError::failed("panicked: boom")));
}

// MARK: Decoders

/// The only test that makes `HelloVideo`s, which leave their sink in a static.
#[test]
fn video_decoders_push_frames_while_they_live() {
    let host = load::<Hello>();
    host.activate().unwrap();
    let factory = host.video_decoder("video").unwrap();
    let format = VideoFormat::new("hello", PixelSize { width: 4, height: 2 });
    assert_eq!(factory.support(&format, &[VideoPixelFormat::NV12]), DecoderSupport::Software);
    let refused = DecoderSupport::None("only hello in NV12".into());
    assert_eq!(factory.support(&format, &[VideoPixelFormat::P010]), refused);
    let configuration = VideoDecoderConfiguration {
        format,
        accepting: vec![VideoPixelFormat::NV12],
        held_frames: 4,
        background: false,
    };
    let mut decoder = factory.make(&configuration).unwrap();
    assert_eq!(
        (decoder.output_format(), decoder.output_delay(), decoder.output_is_native()),
        (VideoPixelFormat::NV12, 0, true)
    );
    let mut packet = host.packet(0, &[7]);
    packet.pts = Some(MediaTime::new(2, 25));
    decoder.decode(&packet).unwrap();
    let frames = decoder.frames();
    assert_eq!(frames.iter().map(|frame| frame.pts).collect::<Vec<_>>(), [MediaTime::new(2, 25)]);
    assert_eq!(decoder.frames_in_flight_decreases(), 1);
    assert_eq!(decoder.frames_in_flight(), 0);
    decoder.drain().unwrap();
    decoder.flush();
    drop(decoder);
    // The recorder is gone with the decoder: pushing now would use freed memory.
    let sink = KEPT_BY_VIDEO.lock().unwrap().take().unwrap();
    sink.push(&frame(PixelSize { width: 2, height: 2 }, MediaTime::ZERO));
    sink.frames_in_flight_did_decrease();
}

#[test]
fn audio_decoders_write_to_the_sink_lent_to_each_call() {
    let host = load::<Hello>();
    host.activate().unwrap();
    let factory = host.audio_decoder("audio").unwrap();
    let format = AudioFormat::new("hello", 48_000, 2);
    assert_eq!(factory.support(&AudioFormat::new("aac", 48_000, 2)), DecoderSupport::None("only hello".into()));
    let eac3 = PcmFormat { sample_rate: 192_000, channel_count: 2, passthrough: Some("eac3".into()) };
    assert_eq!(factory.passthrough_format(&AudioFormat::new("eac3", 48_000, 6)), Some(eac3));
    assert_eq!(factory.passthrough_format(&format), None);
    let output = PcmFormat { sample_rate: 48_000, channel_count: 2, passthrough: None };
    let mut decoder = factory.make(&format, &output).unwrap();
    let mut packet = host.packet(1, &[3]);
    packet.pts = Some(MediaTime::new(1, 48_000));
    decoder.decode(&packet).unwrap();
    drop(packet);
    assert_eq!(host.live_references(), 1, "the decoder keeps the packet's bytes");
    decoder.drain().unwrap();
    let writes = [
        PcmWrite { samples: vec![3.0, 3.0], pts: Some(MediaTime::new(1, 48_000)) },
        PcmWrite { samples: vec![0.0, 0.0], pts: None },
    ];
    assert_eq!(decoder.writes(), writes);
    decoder.flush();
    drop(decoder);
    assert_eq!(host.live_references(), 0);
}

#[test]
fn subtitle_decoders_add_events() {
    let host = load::<Hello>();
    host.activate().unwrap();
    let factory = host.subtitle_decoder("subtitle").unwrap();
    assert_eq!(factory.support(&SubtitleFormat::new("hello")), DecoderSupport::Hardware);
    let mut ass = factory.make(&SubtitleFormat::new("hello")).unwrap();
    assert_eq!((ass.kind(), ass.ass_header()), (SubtitleKind::Ass, Some("[Script Info]")));
    let line = "0,0,Default,,0,0,0,,Hi".to_owned();
    let added = ass.decode(&host.packet(2, b"Hi")).unwrap();
    assert_eq!(added, [SubtitleEvent::Ass { pts: MediaTime::ZERO, duration: None, line }]);

    let mut bitmap = factory.make(&SubtitleFormat::new("hello-bitmap")).unwrap();
    assert_eq!((bitmap.kind(), bitmap.ass_header()), (SubtitleKind::Bitmap, None));
    let rect =
        SubtitleBitmap { frame: PixelRect { x: 1, y: 2, width: 2, height: 1 }, stride: 8, pixels: PIXELS.to_vec() };
    let event = SubtitleEvent::Bitmap {
        pts: MediaTime::ZERO,
        duration: Some(MediaTime::new(1, 1)),
        canvas_size: PixelSize { width: 640, height: 480 },
        rects: vec![rect],
    };
    assert_eq!(bitmap.decode(&host.packet(2, b"")).unwrap(), [event]);
    bitmap.flush();
}

// MARK: Host

/// Keeps its host and logs what its storage and resources are.
struct Keeper;

static KEPT_HOST: Mutex<Option<ModuleHost>> = Mutex::new(None);

impl FlowModule for Keeper {
    const USES: &'static [Capability] = &[];

    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        *KEPT_HOST.lock().unwrap() = Some(host);
        Ok(Self)
    }

    fn activate(&mut self, _components: &ComponentRegistry) -> Result<(), ModuleError> {
        let host = (*KEPT_HOST.lock().unwrap()).unwrap();
        let shown = |directory: Result<std::path::PathBuf, ModuleError>| match directory {
            Ok(path) => path.is_dir().to_string(),
            Err(error) => error.to_string(),
        };
        host.log(LogLevel::Info, &format!("storage {}", shown(host.storage_directory())));
        host.log(LogLevel::Info, &format!("resources {}", shown(host.resources_directory())));
        host.log(LogLevel::Info, &host.component_id("node"));
        Ok(())
    }
}

#[test]
fn the_host_gives_storage_resources_and_references() {
    let storage = std::env::temp_dir().join(format!("flow-module-sdk-storage-{}", std::process::id()));
    let host = TestHost::builder().module_id(MODULE_ID).storage(&storage).load::<Keeper>().unwrap();
    host.activate().unwrap();
    assert_eq!(
        messages(&host),
        ["storage true", "resources the bundle has no Contents/Resources (failed)", "com.example.test.node"]
    );
    std::fs::remove_dir_all(storage).unwrap();

    let module_host = (*KEPT_HOST.lock().unwrap()).unwrap();
    let panicked = catch_unwind(AssertUnwindSafe(|| module_host.make_reference(1))).err().unwrap();
    let message = "make_reference outside a call from Flow; see make_reference_unchecked";
    assert_eq!(panicked.downcast_ref::<&str>(), Some(&message));
    assert!(catch_unwind(AssertUnwindSafe(|| module_host.share_bytes(vec![1]))).is_err());
    // The test holds the module alive through `host`.
    let reference = unsafe { module_host.make_reference_unchecked(1) };
    assert_eq!(host.live_references(), 1);
    drop(reference);
    assert_eq!(host.live_references(), 0);
}
