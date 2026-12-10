use crate::abi::{AbiStruct, Revoker, drop_context, guard, into_context, report, slice};
use crate::error::ModuleError;
use crate::host::ModuleHost;
use crate::media::{Attachment, FlowAttachmentStorage, FlowTrackStorage, MediaTime, ProbeScore, SeekMode, Track};
use crate::packet::Packet;
use crate::source::{HostMediaSource, MediaOpener};
use flow_module_sdk_sys::*;
use std::ffi::c_void;
use std::ptr::addr_of_mut;

/// Makes demuxers for the sources it recognizes.
pub trait DemuxerFactory: Send + Sync + 'static {
    type Product: Demuxer;
    fn id(&self) -> &str;
    /// Control plane. `ProbeScore::UNSUPPORTED` if this demuxer cannot read `source`.
    fn probe(&self, source: &HostMediaSource) -> ProbeScore;
    /// Control plane. `source` and `opener` stay valid while the demuxer lives.
    fn make(&self, source: HostMediaSource, opener: MediaOpener) -> Result<Self::Product, ModuleError>;
}

/// Stops a demuxer's blocked calls from any thread.
pub type Canceller = Box<dyn Fn() + Send + Sync>;

/// A container parser. Every method runs on Flow's Demux thread, one at a time; the canceller runs on any thread, also
/// during them.
pub trait Demuxer: Send + 'static {
    /// Read once, after `make`.
    fn tracks(&self) -> Vec<Track>;
    /// Embedded files; read once, after `make`.
    fn attachments(&self) -> Vec<Attachment> {
        Vec::new()
    }
    /// Read once, after `make`: what makes `read_packet` and `seek` return soon and every later call fail, also while
    /// they run; Flow then cancels the demuxer's source, and the demuxer cancels sources it opened itself. `None` by
    /// default, for demuxers that block only in their source.
    fn canceller(&self) -> Option<Canceller> {
        None
    }
    /// Before the first `read_packet`, and again when the subtitle track changes; packets of other tracks need not be
    /// read. A track enabled later delivers packets from the next `seek` on.
    fn set_enabled_tracks(&mut self, indices: &[i32]);
    /// The next packet in file order; `None` at the end of the stream. Fail only for errors, which end the playback.
    fn read_packet(&mut self) -> Result<Option<Packet>, ModuleError>;
    /// Repositions so the next packets start at the keyframe at or before `time` for every enabled track; enabled
    /// subtitle tracks also send again the packets still showing there.
    fn seek(&mut self, time: MediaTime, mode: SeekMode) -> Result<(), ModuleError>;
}

// MARK: Bridges

/// A demuxer as the FlowDemuxer Flow calls; `ctx` holds it until `destroy`, with its tracks and attachments converted
/// once as they are stable. Callbacks borrow only the fields they use: `cancel` runs during the others.
struct DemuxerBridge<D> {
    demuxer: D,
    canceller: Option<Canceller>,
    tracks: Vec<FlowTrackStorage>,
    attachments: Vec<FlowAttachmentStorage>,
    host: ModuleHost,
    /// Last, so it revokes the source and opener after the demuxer and canceller dropped.
    _revoker: Revoker,
}

fn demuxer_vtable<D: Demuxer>(demuxer: D, host: ModuleHost, revoker: Revoker) -> FlowDemuxer {
    unsafe extern "C" fn track_count<D: Demuxer>(ctx: *mut c_void) -> u32 {
        unsafe { &(*ctx.cast::<DemuxerBridge<D>>()).tracks }.len() as u32
    }
    unsafe extern "C" fn track<D: Demuxer>(ctx: *mut c_void, index: u32, track: *mut FlowTrack) {
        let tracks = unsafe { &(*ctx.cast::<DemuxerBridge<D>>()).tracks };
        if let (false, Some(storage)) = (track.is_null(), tracks.get(index as usize)) {
            unsafe { storage.flow.write(track) };
        }
    }
    unsafe extern "C" fn attachment_count<D: Demuxer>(ctx: *mut c_void) -> u32 {
        unsafe { &(*ctx.cast::<DemuxerBridge<D>>()).attachments }.len() as u32
    }
    unsafe extern "C" fn attachment<D: Demuxer>(ctx: *mut c_void, index: u32, attachment: *mut FlowAttachment) {
        let attachments = unsafe { &(*ctx.cast::<DemuxerBridge<D>>()).attachments };
        if let (false, Some(storage)) = (attachment.is_null(), attachments.get(index as usize)) {
            unsafe { storage.flow.write(attachment) };
        }
    }
    unsafe extern "C" fn set_enabled_tracks<D: Demuxer>(ctx: *mut c_void, indices: *const i32, count: u32) {
        let demuxer = unsafe { &mut *addr_of_mut!((*ctx.cast::<DemuxerBridge<D>>()).demuxer) };
        guard((), || demuxer.set_enabled_tracks(unsafe { slice(indices, count) }));
    }
    unsafe extern "C" fn read_packet<D: Demuxer>(
        ctx: *mut c_void,
        packet: *mut FlowPacket,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = ctx.cast::<DemuxerBridge<D>>();
        let demuxer = unsafe { &mut *addr_of_mut!((*bridge).demuxer) };
        report(unsafe { &(*bridge).host }, error, || {
            let Some(next) = demuxer.read_packet()? else { return Ok(FLOW_END_OF_STREAM) };
            if !packet.is_null() {
                unsafe { next.into_flow().write(packet) };
            }
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn seek<D: Demuxer>(ctx: *mut c_void, time: FlowTime, mode: i32, error: *mut FlowError) -> i32 {
        let bridge = ctx.cast::<DemuxerBridge<D>>();
        let demuxer = unsafe { &mut *addr_of_mut!((*bridge).demuxer) };
        report(unsafe { &(*bridge).host }, error, || {
            let mode = if mode == FLOW_SEEK_EXACT { SeekMode::Exact } else { SeekMode::Keyframe };
            demuxer.seek(MediaTime::from_flow(time).unwrap_or(MediaTime::ZERO), mode)?;
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn cancel<D: Demuxer>(ctx: *mut c_void) {
        if let Some(canceller) = unsafe { &(*ctx.cast::<DemuxerBridge<D>>()).canceller } {
            guard((), canceller);
        }
    }
    let canceller = demuxer.canceller();
    let cancels = canceller.is_some();
    let tracks = demuxer.tracks().into_iter().map(FlowTrackStorage::new).collect();
    let attachments = demuxer.attachments().into_iter().map(FlowAttachmentStorage::new).collect();
    FlowDemuxer {
        ctx: into_context(DemuxerBridge { demuxer, canceller, tracks, attachments, host, _revoker: revoker }),
        track_count: Some(track_count::<D>),
        track: Some(track::<D>),
        attachment_count: Some(attachment_count::<D>),
        attachment: Some(attachment::<D>),
        set_enabled_tracks: Some(set_enabled_tracks::<D>),
        read_packet: Some(read_packet::<D>),
        seek: Some(seek::<D>),
        cancel: if cancels { Some(cancel::<D>) } else { None },
        destroy: Some(drop_context::<DemuxerBridge<D>>),
        ..FlowDemuxer::empty()
    }
}

struct DemuxerFactoryBridge<F> {
    factory: F,
    host: ModuleHost,
}

pub(crate) fn demuxer_factory_vtable<F: DemuxerFactory>(factory: F, host: ModuleHost) -> FlowDemuxerFactory {
    unsafe extern "C" fn probe<F: DemuxerFactory>(ctx: *mut c_void, source: *const FlowMediaSource) -> i32 {
        let bridge = unsafe { &*ctx.cast::<DemuxerFactoryBridge<F>>() };
        if source.is_null() {
            return FLOW_PROBE_UNSUPPORTED;
        }
        // Valid only during the call: Flow's source has no destroy.
        let revoker = Revoker::new();
        let source = unsafe { HostMediaSource::new(source, bridge.host, revoker.validity()) };
        guard(FLOW_PROBE_UNSUPPORTED, || bridge.factory.probe(&source).0)
    }
    unsafe extern "C" fn make<F: DemuxerFactory>(
        ctx: *mut c_void,
        source: *const FlowMediaSource,
        opener: *const FlowMediaOpener,
        demuxer: *mut FlowDemuxer,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &*ctx.cast::<DemuxerFactoryBridge<F>>() };
        report(&bridge.host, error, || {
            if source.is_null() || opener.is_null() || demuxer.is_null() {
                return Err(ModuleError::failed("no source, opener, or demuxer"));
            }
            // A failed make drops `revoker`, revoking the source and opener the factory may have kept.
            let revoker = Revoker::new();
            let source = unsafe { HostMediaSource::new(source, bridge.host, revoker.validity()) };
            let opener = unsafe { MediaOpener::new(opener, bridge.host, revoker.validity()) };
            let made = bridge.factory.make(source, opener)?;
            unsafe { demuxer_vtable(made, bridge.host, revoker).write(demuxer) };
            Ok(FLOW_OK)
        })
    }
    FlowDemuxerFactory {
        ctx: into_context(DemuxerFactoryBridge { factory, host }),
        probe: Some(probe::<F>),
        make: Some(make::<F>),
        destroy: Some(drop_context::<DemuxerFactoryBridge<F>>),
        ..FlowDemuxerFactory::empty()
    }
}
