use super::{Component, Components, ModuleObject, Registration, Shared, call, checked, set_error};
use crate::abi::{AbiStruct, Validity, flow_str, string};
use crate::error::{ErrorCode, ModuleError};
use crate::host::{Capability, ModuleHost};
use crate::media::{Attachment, MediaTime, ProbeScore, SeekMode, Track};
use crate::packet::Packet;
use crate::source::{HostMediaSource, MediaSource, media_source_vtable};
use flow_module_sdk_sys::*;
use std::ffi::c_void;
use std::ops::Deref;
use std::ptr;
use std::sync::{Arc, Weak};

/// A `FlowMediaSourceFactory` the module registered.
pub struct TestMediaSourceFactory {
    pub id: String,
    /// Lowercased.
    pub schemes: Vec<String>,
    factory: Arc<ModuleObject<FlowMediaSourceFactory>>,
    host: ModuleHost,
}

impl Component for TestMediaSourceFactory {
    type VTable = FlowMediaSourceFactory;
    const CAPABILITY: Capability = Capability::MEDIA_SOURCE;

    fn id(&self) -> &str {
        &self.id
    }

    fn new(registration: Registration<Self::VTable>, shared: &Arc<Shared>) -> Result<Self, ModuleError> {
        let Registration { id, schemes, vtable, lifetime } = registration;
        Ok(Self { id, schemes, factory: ModuleObject::new(vtable, lifetime), host: shared.host })
    }

    fn list(components: &mut Components) -> &mut Vec<Arc<Self>> {
        &mut components.media_sources
    }
}

impl TestMediaSourceFactory {
    pub fn open(&self, url: &str) -> Result<TestMediaSource, ModuleError> {
        let vtable = &self.factory.vtable;
        let open = vtable.open.expect("the SDK sets open");
        let mut source = FlowMediaSource::empty();
        checked(|error| unsafe { open(vtable.ctx, flow_str(url), &mut source, error) })?;
        // Valid until dropped: this host is Flow.
        let source = unsafe { HostMediaSource::new(&source, self.host, Validity::permanent()) };
        Ok(TestMediaSource { source, _factory: self.factory.clone() })
    }
}

/// A `FlowMediaSource` the module opened, read through the SDK's `HostMediaSource`; destroyed when dropped. Pass it
/// to `TestDemuxerFactory::make` to demux it.
pub struct TestMediaSource {
    source: HostMediaSource,
    _factory: Arc<ModuleObject<FlowMediaSourceFactory>>,
}

impl TestMediaSource {
    /// The URL it was opened at, or redirected to; what `MediaSource::url` gives a demuxer.
    pub fn url(&self) -> &str {
        self.source.url()
    }
}

impl Deref for TestMediaSource {
    type Target = HostMediaSource;

    fn deref(&self) -> &HostMediaSource {
        &self.source
    }
}

impl MediaSource for TestMediaSource {
    fn url(&self) -> Option<&str> {
        Some(self.source.url())
    }

    fn is_seekable(&self) -> bool {
        self.source.is_seekable()
    }

    fn length(&self) -> Option<i64> {
        self.source.length()
    }

    fn read(&self, buffer: &mut [u8], offset: i64) -> Result<usize, ModuleError> {
        self.source.read(buffer, offset)
    }

    fn cancel(&self) {
        self.source.cancel();
    }
}

/// The FlowMediaSource Flow passes a demuxer, without `destroy`, which this calls when dropped.
struct HeldSource {
    vtable: FlowMediaSource,
    destroy: unsafe extern "C" fn(*mut c_void),
}

impl HeldSource {
    fn new<S: MediaSource>(source: S, host: ModuleHost) -> Box<Self> {
        let vtable = media_source_vtable(source, "", host);
        let destroy = vtable.destroy.expect("the SDK sets destroy");
        Box::new(Self { vtable: FlowMediaSource { destroy: None, ..vtable }, destroy })
    }
}

impl Drop for HeldSource {
    fn drop(&mut self) {
        unsafe { (self.destroy)(self.vtable.ctx) };
    }
}

/// A source borrowed for one call, which `HeldSource` drops before it returns.
struct Borrowed<S>(*const S);

unsafe impl<S: Sync> Send for Borrowed<S> {}
unsafe impl<S: Sync> Sync for Borrowed<S> {}

impl<S: MediaSource> MediaSource for Borrowed<S> {
    fn url(&self) -> Option<&str> {
        unsafe { &*self.0 }.url()
    }

    fn is_seekable(&self) -> bool {
        unsafe { &*self.0 }.is_seekable()
    }

    fn length(&self) -> Option<i64> {
        unsafe { &*self.0 }.length()
    }

    fn read(&self, buffer: &mut [u8], offset: i64) -> Result<usize, ModuleError> {
        unsafe { &*self.0 }.read(buffer, offset)
    }

    fn cancel(&self) {
        unsafe { &*self.0 }.cancel();
    }
}

/// The FlowMediaOpener Flow passes a demuxer: opens URLs through the host's media sources, as Flow does.
struct OpenerBridge {
    vtable: FlowMediaOpener,
    shared: Weak<Shared>,
    host: ModuleHost,
}

impl OpenerBridge {
    fn new(shared: Weak<Shared>, host: ModuleHost) -> Box<Self> {
        unsafe extern "C" fn open(
            ctx: *mut c_void,
            url: FlowStr,
            source: *mut FlowMediaSource,
            error: *mut FlowError,
        ) -> i32 {
            let bridge = unsafe { &*ctx.cast::<OpenerBridge>() };
            let url = unsafe { string(url) };
            let shared =
                bridge.shared.upgrade().ok_or_else(|| ModuleError::new(ErrorCode::REVOKED, "the host is gone"));
            match shared.and_then(|shared| shared.open(&url)) {
                Ok(opened) => {
                    unsafe { media_source_vtable(opened, &url, bridge.host).write(source) };
                    FLOW_OK
                }
                Err(failure) => {
                    set_error(error, &failure.message);
                    failure.code.0
                }
            }
        }
        let mut bridge = Box::new(Self { vtable: FlowMediaOpener::empty(), shared, host });
        bridge.vtable.ctx = ptr::from_mut(&mut *bridge).cast();
        bridge.vtable.open = Some(open);
        bridge
    }
}

/// A `FlowDemuxerFactory` the module registered.
pub struct TestDemuxerFactory {
    pub id: String,
    factory: Arc<ModuleObject<FlowDemuxerFactory>>,
    host: ModuleHost,
    shared: Weak<Shared>,
}

impl Component for TestDemuxerFactory {
    type VTable = FlowDemuxerFactory;
    const CAPABILITY: Capability = Capability::MEDIA_DEMUXER;

    fn id(&self) -> &str {
        &self.id
    }

    fn new(registration: Registration<Self::VTable>, shared: &Arc<Shared>) -> Result<Self, ModuleError> {
        let Registration { id, vtable, lifetime, .. } = registration;
        let factory = ModuleObject::new(vtable, lifetime);
        Ok(Self { id, factory, host: shared.host, shared: Arc::downgrade(shared) })
    }

    fn list(components: &mut Components) -> &mut Vec<Arc<Self>> {
        &mut components.demuxers
    }
}

impl TestDemuxerFactory {
    pub fn probe<S: MediaSource>(&self, source: &S) -> ProbeScore {
        let vtable = &self.factory.vtable;
        let probe = vtable.probe.expect("the SDK sets probe");
        let held = HeldSource::new(Borrowed(ptr::from_ref(source)), self.host);
        ProbeScore(unsafe { probe(vtable.ctx, &held.vtable) })
    }

    /// A demuxer of `source`, which the demuxer reads until dropped; the URLs it opens are opened through the host's
    /// media sources.
    pub fn make<S: MediaSource>(&self, source: S) -> Result<TestDemuxer, ModuleError> {
        let vtable = &self.factory.vtable;
        let make = vtable.make.expect("the SDK sets make");
        let source = HeldSource::new(source, self.host);
        let opener = OpenerBridge::new(self.shared.clone(), self.host);
        let mut demuxer = FlowDemuxer::empty();
        checked(|error| unsafe { make(vtable.ctx, &source.vtable, &opener.vtable, &mut demuxer, error) })?;
        let demuxer = ModuleObject::new(demuxer, self.factory.lifetime.clone());
        let flow = &demuxer.vtable;
        let tracks = (0..flow.track_count.map_or(0, |count| unsafe { count(flow.ctx) }))
            .map(|index| {
                let mut track = FlowTrack::empty();
                if let Some(read) = flow.track {
                    unsafe { read(flow.ctx, index, &mut track) };
                }
                unsafe { Track::from_flow(&track) }
            })
            .collect();
        let attachments = (0..flow.attachment_count.map_or(0, |count| unsafe { count(flow.ctx) }))
            .map(|index| {
                let mut attachment = FlowAttachment::empty();
                if let Some(read) = flow.attachment {
                    unsafe { read(flow.ctx, index, &mut attachment) };
                }
                unsafe { Attachment::from_flow(&attachment) }
            })
            .collect();
        Ok(TestDemuxer { demuxer, tracks, attachments, host: self.host, _source: source, _opener: opener })
    }
}

/// A `FlowDemuxer` the module made; destroyed when dropped, before its source. Tracks and attachments are read once,
/// as they are stable.
pub struct TestDemuxer {
    demuxer: Arc<ModuleObject<FlowDemuxer>>,
    tracks: Vec<Track>,
    attachments: Vec<Attachment>,
    host: ModuleHost,
    _source: Box<HeldSource>,
    _opener: Box<OpenerBridge>,
}

impl TestDemuxer {
    pub fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    pub fn attachments(&self) -> &[Attachment] {
        &self.attachments
    }

    pub fn set_enabled_tracks(&mut self, indices: &[i32]) {
        let vtable = &self.demuxer.vtable;
        if let Some(set) = vtable.set_enabled_tracks {
            unsafe { set(vtable.ctx, indices.as_ptr(), indices.len() as u32) };
        }
    }

    /// The next packet, holding the count the module passed; `None` at the end of the stream.
    pub fn read_packet(&mut self) -> Result<Option<Packet>, ModuleError> {
        let vtable = &self.demuxer.vtable;
        let read = vtable.read_packet.expect("the SDK sets read_packet");
        let mut packet = FlowPacket::empty();
        match call(|error| unsafe { read(vtable.ctx, &mut packet, error) }) {
            (FLOW_OK, _) => Ok(Some(unsafe { Packet::taking(packet, self.host) })),
            (FLOW_END_OF_STREAM, _) => Ok(None),
            (code, message) => Err(ModuleError::new(ErrorCode(code), message)),
        }
    }

    pub fn seek(&mut self, time: MediaTime, mode: SeekMode) -> Result<(), ModuleError> {
        let vtable = &self.demuxer.vtable;
        let seek = vtable.seek.expect("the SDK sets seek");
        let mode = if mode == SeekMode::Exact { FLOW_SEEK_EXACT } else { FLOW_SEEK_KEYFRAME };
        checked(|error| unsafe { seek(vtable.ctx, MediaTime::flow(Some(time)), mode, error) })
    }

    /// `FlowDemuxer.cancel`, if the demuxer has a `canceller`.
    pub fn cancel(&self) {
        if let Some(cancel) = self.demuxer.vtable.cancel {
            unsafe { cancel(self.demuxer.vtable.ctx) };
        }
    }
}
