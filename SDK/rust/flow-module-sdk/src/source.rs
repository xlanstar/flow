use crate::abi::{AbiStruct, Validity, bytes, drop_context, flow_str, guard, into_context, report, string};
use crate::error::{ErrorCode, ModuleError};
use crate::host::ModuleHost;
use flow_module_sdk_sys::*;
use std::ffi::c_void;

/// Random-access bytes. Read on Flow's Demux thread; `cancel` comes from any thread.
pub trait MediaSource: Send + Sync + 'static {
    /// Read once, after `open`: the URL after redirects; `None` (the default) for the URL opened.
    fn url(&self) -> Option<&str> {
        None
    }
    fn is_seekable(&self) -> bool;
    /// Total size; `None` if unknown (live).
    fn length(&self) -> Option<i64>;
    /// May block on I/O: reads up to `buffer.len()` bytes at `offset`; returns the count, 0 at end of file.
    fn read(&self, buffer: &mut [u8], offset: i64) -> Result<usize, ModuleError>;
    /// Any thread: makes a blocked `read` return soon and every later one fail. Cannot be undone. Does nothing by
    /// default, for sources whose reads never block for long.
    fn cancel(&self) {}
}

/// Opens media sources for the URL schemes it handles.
pub trait MediaSourceFactory: Send + Sync + 'static {
    type Product: MediaSource;
    /// Stable id, e.g. `com.example.smb.source`.
    fn id(&self) -> &str;
    /// Lowercased URL schemes, e.g. `&["smb"]`.
    fn schemes(&self) -> &[&str];
    /// Control plane, may block on I/O. Fail to let the next factory try.
    fn open(&self, url: &str) -> Result<Self::Product, ModuleError>;
}

/// A media source from Flow: the one a demuxer reads, or one `MediaOpener` opened, which dropping destroys. Valid while
/// the demuxer lives; once it is destroyed, `read` fails with `ErrorCode::REVOKED` and the rest do nothing.
pub struct HostMediaSource {
    vtable: FlowMediaSource,
    url: String,
    host: ModuleHost,
    validity: Validity,
}

// Flow's source follows the threads MediaSource names, while `validity` holds.
unsafe impl Send for HostMediaSource {}
unsafe impl Sync for HostMediaSource {}

impl HostMediaSource {
    /// # Safety
    /// `source` is a source Flow made, valid while `validity` holds and until this is dropped.
    pub(crate) unsafe fn new(source: *const FlowMediaSource, host: ModuleHost, validity: Validity) -> Self {
        let vtable = unsafe { FlowMediaSource::read(source) };
        let url = vtable.url.map_or_else(String::new, |url| unsafe { string(url(vtable.ctx)) });
        Self { vtable, url, host, validity }
    }

    pub fn url(&self) -> &str {
        &self.url
    }

    pub fn is_seekable(&self) -> bool {
        let seekable =
            self.vtable.is_seekable.map(|seekable| self.validity.with(|| unsafe { seekable(self.vtable.ctx) }));
        seekable.flatten().is_some_and(|seekable| seekable != 0)
    }

    /// `None` if unknown (live).
    pub fn length(&self) -> Option<i64> {
        let length = self.vtable.length.and_then(|length| self.validity.with(|| unsafe { length(self.vtable.ctx) }));
        length.filter(|length| *length >= 0)
    }

    /// Reads up to `buffer.len()` bytes at `offset`; the count, 0 at end of file.
    pub fn read(&self, buffer: &mut [u8], offset: i64) -> Result<usize, ModuleError> {
        let read = self.vtable.read.ok_or_else(|| ModuleError::failed("the source cannot be read"))?;
        let mut error = FlowError::empty();
        let count = self
            .validity
            .with(|| unsafe {
                read(self.vtable.ctx, buffer.as_mut_ptr().cast(), buffer.len() as u64, offset, &mut error)
            })
            .ok_or_else(Validity::revoked)?;
        let message = self.host.take_message(&mut error);
        usize::try_from(count)
            .map_err(|_| ModuleError::new(ErrorCode(i32::try_from(count).unwrap_or(FLOW_ERROR_FAILED)), message))
    }

    pub fn cancel(&self) {
        if let Some(cancel) = self.vtable.cancel {
            self.validity.with(|| unsafe { cancel(self.vtable.ctx) });
        }
    }
}

impl Drop for HostMediaSource {
    fn drop(&mut self) {
        // Only sources from MediaOpener have one: the demuxer's stays Flow's.
        if let Some(destroy) = self.vtable.destroy {
            self.validity.with(|| unsafe { destroy(self.vtable.ctx) });
        }
    }
}

/// Opens further URLs through the media sources registered in Flow, for demuxers of playlists and segments. Valid while
/// the demuxer lives; afterwards `open` fails with `ErrorCode::REVOKED`. The sources it opens stay valid until dropped.
pub struct MediaOpener {
    vtable: FlowMediaOpener,
    host: ModuleHost,
    validity: Validity,
}

// Flow's opener may be called on any thread while `validity` holds.
unsafe impl Send for MediaOpener {}
unsafe impl Sync for MediaOpener {}

impl MediaOpener {
    /// # Safety
    /// `opener` is valid while `validity` holds.
    pub(crate) unsafe fn new(opener: *const FlowMediaOpener, host: ModuleHost, validity: Validity) -> Self {
        Self { vtable: unsafe { FlowMediaOpener::read(opener) }, host, validity }
    }

    /// Control plane, may block on I/O.
    pub fn open(&self, url: &str) -> Result<HostMediaSource, ModuleError> {
        let open = self.vtable.open.ok_or_else(|| ModuleError::failed("Flow opens no URLs"))?;
        self.validity
            .with(|| {
                let mut source = FlowMediaSource::empty();
                self.host.check(|error| unsafe { open(self.vtable.ctx, flow_str(url), &mut source, error) })?;
                // The caller destroys it: valid past the demuxer.
                Ok(unsafe { HostMediaSource::new(&source, self.host, Validity::permanent()) })
            })
            .unwrap_or_else(|| Err(Validity::revoked()))
    }
}

// MARK: Bridges

/// A media source as the FlowMediaSource Flow reads; `ctx` holds it, with its URL read once as it is stable.
struct MediaSourceBridge<S> {
    source: S,
    url: String,
    host: ModuleHost,
}

/// The vtable of `source`, opened at `opened`, which `destroy` drops.
pub(crate) fn media_source_vtable<S: MediaSource>(source: S, opened: &str, host: ModuleHost) -> FlowMediaSource {
    unsafe extern "C" fn url<S: MediaSource>(ctx: *mut c_void) -> FlowStr {
        flow_str(&unsafe { &*ctx.cast::<MediaSourceBridge<S>>() }.url)
    }
    unsafe extern "C" fn is_seekable<S: MediaSource>(ctx: *mut c_void) -> u8 {
        guard(0, || u8::from(unsafe { &*ctx.cast::<MediaSourceBridge<S>>() }.source.is_seekable()))
    }
    unsafe extern "C" fn length<S: MediaSource>(ctx: *mut c_void) -> i64 {
        guard(-1, || unsafe { &*ctx.cast::<MediaSourceBridge<S>>() }.source.length().unwrap_or(-1))
    }
    unsafe extern "C" fn read<S: MediaSource>(
        ctx: *mut c_void,
        buffer: *mut c_void,
        count: u64,
        offset: i64,
        error: *mut FlowError,
    ) -> i64 {
        let bridge = unsafe { &*ctx.cast::<MediaSourceBridge<S>>() };
        report(&bridge.host, error, || {
            let buffer: &mut [u8] = if buffer.is_null() || count == 0 {
                &mut []
            } else {
                unsafe { std::slice::from_raw_parts_mut(buffer.cast(), count as usize) }
            };
            Ok(bridge.source.read(buffer, offset)?.min(buffer.len()) as i64)
        })
    }
    unsafe extern "C" fn cancel<S: MediaSource>(ctx: *mut c_void) {
        guard((), || unsafe { &*ctx.cast::<MediaSourceBridge<S>>() }.source.cancel());
    }
    let url_text = source.url().unwrap_or(opened).to_owned();
    FlowMediaSource {
        ctx: into_context(MediaSourceBridge { source, url: url_text, host }),
        url: Some(url::<S>),
        is_seekable: Some(is_seekable::<S>),
        length: Some(length::<S>),
        read: Some(read::<S>),
        cancel: Some(cancel::<S>),
        destroy: Some(drop_context::<MediaSourceBridge<S>>),
        ..FlowMediaSource::empty()
    }
}

struct MediaSourceFactoryBridge<F> {
    factory: F,
    host: ModuleHost,
}

pub(crate) fn media_source_factory_vtable<F: MediaSourceFactory>(
    factory: F,
    host: ModuleHost,
) -> FlowMediaSourceFactory {
    unsafe extern "C" fn open<F: MediaSourceFactory>(
        ctx: *mut c_void,
        url: FlowStr,
        source: *mut FlowMediaSource,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &*ctx.cast::<MediaSourceFactoryBridge<F>>() };
        report(&bridge.host, error, || {
            let url =
                std::str::from_utf8(unsafe { bytes(url) }).map_err(|_| ModuleError::failed("the URL is not UTF-8"))?;
            let opened = bridge.factory.open(url)?;
            unsafe { media_source_vtable(opened, url, bridge.host).write(source) };
            Ok(FLOW_OK)
        })
    }
    FlowMediaSourceFactory {
        ctx: into_context(MediaSourceFactoryBridge { factory, host }),
        open: Some(open::<F>),
        destroy: Some(drop_context::<MediaSourceFactoryBridge<F>>),
        ..FlowMediaSourceFactory::empty()
    }
}
