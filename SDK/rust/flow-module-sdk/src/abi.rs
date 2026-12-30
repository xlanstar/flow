//! What the bridges share: callbacks that stop panics at the boundary, structs read and written as far as their `size`,
//! what Flow passes a component for its life, and strings.

use crate::error::{ErrorCode, ModuleError};
use crate::host::ModuleHost;
use flow_module_sdk_sys::*;
use std::any::Any;
use std::cell::Cell;
use std::mem::size_of;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::sync::{Arc, PoisonError, RwLock};

/// A `flow_module.h` struct that starts with `uint32_t size` and grows only at the end.
pub(crate) trait AbiStruct: Default + Copy {
    /// Zeroed with `size` set to its `sizeof`, for a struct this side writes or the callee fills.
    fn empty() -> Self;

    /// A struct the other side wrote: only the fields within its `size`, the rest zero, so one built against an older
    /// header reads as it meant.
    ///
    /// # Safety
    /// `source` points to a struct of this type whose first `size` bytes are readable.
    unsafe fn read(source: *const Self) -> Self {
        let mut value = Self::default();
        let size = (unsafe { source.cast::<u32>().read() } as usize).min(size_of::<Self>());
        unsafe { ptr::copy_nonoverlapping(source.cast::<u8>(), ptr::from_mut(&mut value).cast::<u8>(), size) };
        value
    }

    /// Fills a struct the caller passed: only the fields within the `size` it set.
    ///
    /// # Safety
    /// `target` points to a struct of this type whose first `size` bytes are writable.
    unsafe fn write(&self, target: *mut Self) {
        let size = (unsafe { target.cast::<u32>().read() } as usize).min(size_of::<Self>());
        let offset = size_of::<u32>();
        if size > offset {
            unsafe {
                ptr::copy_nonoverlapping(
                    ptr::from_ref(self).cast::<u8>().add(offset),
                    target.cast::<u8>().add(offset),
                    size - offset,
                );
            }
        }
    }
}

macro_rules! abi_structs {
    ($($name:ident),* $(,)?) => {
        $(impl AbiStruct for $name {
            fn empty() -> Self {
                Self { size: size_of::<Self>() as u32, ..Default::default() }
            }
        })*
    };
}

abi_structs!(
    FlowError,
    FlowHost,
    FlowHDRMetadata,
    FlowVideoFormat,
    FlowAudioFormat,
    FlowSubtitleFormat,
    FlowTrack,
    FlowAttachment,
    FlowPacket,
    FlowVideoFrame,
    FlowMediaSource,
    FlowMediaSourceFactory,
    FlowMediaOpener,
    FlowDemuxer,
    FlowDemuxerFactory,
    FlowFrameSink,
    FlowVideoDecoder,
    FlowVideoDecoderConfiguration,
    FlowVideoDecoderFactory,
    FlowPCMFormat,
    FlowPCMSink,
    FlowAudioDecoder,
    FlowAudioDecoderConfiguration,
    FlowAudioDecoderFactory,
    FlowASSEvent,
    FlowBitmapRect,
    FlowBitmapEvent,
    FlowSubtitleEventSink,
    FlowSubtitleDecoder,
    FlowSubtitleDecoderFactory,
    FlowNodeSpec,
    FlowScratchTexture,
    FlowNodeTextures,
    FlowDisplayNode,
    FlowMetal4NodeTexture,
    FlowMetal4NodePass,
    FlowMetal4Node,
    FlowMetal4SamplerFunction,
    FlowMetal4Sampler,
    FlowStreamSpec,
    FlowFrameNode,
    FlowMetal4WindowFrame,
    FlowMetal4FramePass,
    FlowMetal4FilterNode,
    FlowNodeSink,
    FlowNodeType,
    FlowComponentInfo,
    FlowComponentRegistry,
    FlowModule,
);

thread_local! {
    /// Calls from Flow this thread is in, but FlowModule.destroy: what `ModuleHost::make_reference` checks.
    static FLOW_CALLS: Cell<u32> = const { Cell::new(0) };
}

/// Whether this thread is in a call from Flow.
pub(crate) fn in_flow_call() -> bool {
    FLOW_CALLS.with(Cell::get) > 0
}

/// Runs `body`, which does not unwind, counted as a call from Flow.
fn counted<R>(body: impl FnOnce() -> R) -> R {
    FLOW_CALLS.with(|calls| calls.set(calls.get() + 1));
    let result = body();
    FLOW_CALLS.with(|calls| calls.set(calls.get() - 1));
    result
}

/// Runs a callback from Flow, which a panic must not unwind into: `fallback` if it panics.
pub(crate) fn guard<R>(fallback: R, body: impl FnOnce() -> R) -> R {
    counted(|| catch_unwind(AssertUnwindSafe(body)).unwrap_or(fallback))
}

/// Runs a callback that reports a failure in a `FlowError`: the code of its error, with the message set in `error`. A
/// panic fails with FLOW_ERROR_FAILED and its message.
pub(crate) fn report<R: From<i32>>(
    host: &ModuleHost,
    error: *mut FlowError,
    body: impl FnOnce() -> Result<R, ModuleError>,
) -> R {
    let failure = match counted(|| catch_unwind(AssertUnwindSafe(body))) {
        Ok(Ok(value)) => return value,
        Ok(Err(failure)) => failure,
        Err(payload) => ModuleError::failed(format!("panicked: {}", panic_message(&*payload))),
    };
    R::from(host.fail(error, &failure))
}

fn panic_message(payload: &(dyn Any + Send)) -> &str {
    payload
        .downcast_ref::<&str>()
        .copied()
        .or_else(|| payload.downcast_ref::<String>().map(String::as_str))
        .unwrap_or("unknown")
}

/// Whether what Flow passed a component for its life is still valid, shared by the SDK's wrappers of it (a demuxer's
/// source and opener, a video decoder's sink). A call through a wrapper holds the read lock, so the bridge's `destroy`
/// waits for it before `Revoker` marks it invalid.
#[derive(Clone)]
pub(crate) struct Validity(Arc<RwLock<bool>>);

impl Validity {
    /// Never revoked: for what is valid until dropped, such as a source `MediaOpener` opened.
    pub(crate) fn permanent() -> Self {
        Self(Arc::new(RwLock::new(true)))
    }

    /// `body`'s result while valid; `None` after the component was destroyed.
    pub(crate) fn with<R>(&self, body: impl FnOnce() -> R) -> Option<R> {
        let valid = self.0.read().unwrap_or_else(PoisonError::into_inner);
        valid.then(body)
    }

    /// What a wrapper's call fails with once invalid.
    pub(crate) fn revoked() -> ModuleError {
        ModuleError::new(ErrorCode::REVOKED, "the component it was passed to is destroyed")
    }
}

/// Marks a `Validity` invalid when dropped: the last field of a component's bridge, so it drops after the component;
/// or a local of `make`, so a failed `make` revokes what it passed.
pub(crate) struct Revoker(Validity);

impl Revoker {
    pub(crate) fn new() -> Self {
        Self(Validity(Arc::new(RwLock::new(true))))
    }

    pub(crate) fn validity(&self) -> Validity {
        self.0.clone()
    }
}

impl Drop for Revoker {
    fn drop(&mut self) {
        *self.0.0.write().unwrap_or_else(PoisonError::into_inner) = false;
    }
}

/// `ctx` of a bridge this side made, boxed: `destroy` drops it.
pub(crate) fn into_context<T>(value: T) -> *mut std::ffi::c_void {
    Box::into_raw(Box::new(value)).cast()
}

/// The `destroy` of every bridge `into_context` made.
pub(crate) unsafe extern "C" fn drop_context<T>(ctx: *mut std::ffi::c_void) {
    guard((), || drop(unsafe { Box::from_raw(ctx.cast::<T>()) }));
}

/// `text` as a FlowStr valid while `text` is.
pub(crate) fn flow_str(text: &str) -> FlowStr {
    FlowStr { data: text.as_ptr().cast(), length: text.len() as u64 }
}

/// The bytes of `text`; empty for none.
///
/// # Safety
/// `text` points to `length` readable bytes, or `data` is NULL; they stay valid for `'a`.
pub(crate) unsafe fn bytes<'a>(text: FlowStr) -> &'a [u8] {
    if text.data.is_null() || text.length == 0 {
        return &[];
    }
    unsafe { std::slice::from_raw_parts(text.data.cast(), text.length as usize) }
}

/// The text, invalid UTF-8 repaired; empty for none.
///
/// # Safety
/// As for `bytes`.
pub(crate) unsafe fn string(text: FlowStr) -> String {
    String::from_utf8_lossy(unsafe { bytes(text) }).into_owned()
}

/// `count` items at `list`; empty for NULL.
///
/// # Safety
/// `list` points to `count` items valid for `'a`, or is NULL.
pub(crate) unsafe fn slice<'a, T>(list: *const T, count: impl TryInto<usize>) -> &'a [T] {
    let count = count.try_into().unwrap_or(0);
    if list.is_null() || count == 0 {
        return &[];
    }
    unsafe { std::slice::from_raw_parts(list, count) }
}
