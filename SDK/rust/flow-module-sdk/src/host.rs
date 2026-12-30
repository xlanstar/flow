use crate::abi::{AbiStruct, bytes, flow_str, guard, in_flow_call, string};
use crate::error::{ErrorCode, ModuleError};
use flow_module_sdk_sys::*;
use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2_foundation::{NSString, NSURL};
use objc2_metal::{MTLDevice, MTLLibrary};
use std::ffi::{CStr, OsStr, c_void};
use std::ops::Deref;
use std::os::unix::ffi::OsStrExt;
use std::path::PathBuf;
use std::ptr::NonNull;

/// A feature of the ABI (`FLOW_CAP_*`, `<domain>.<component>[.<feature>]`). Flow and the module each list theirs; only
/// those both list work. Capabilities starting with `x-` carry no stability promise.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Capability(pub &'static str);

const fn capability(name: &'static CStr) -> Capability {
    match std::str::from_utf8(name.to_bytes()) {
        Ok(name) => Capability(name),
        Err(_) => panic!("a capability is UTF-8"),
    }
}

impl Capability {
    pub const MEDIA_SOURCE: Self = capability(FLOW_CAP_MEDIA_SOURCE);
    pub const MEDIA_DEMUXER: Self = capability(FLOW_CAP_MEDIA_DEMUXER);
    pub const VIDEO_DECODER: Self = capability(FLOW_CAP_VIDEO_DECODER);
    pub const AUDIO_DECODER: Self = capability(FLOW_CAP_AUDIO_DECODER);
    pub const SUBTITLE_DECODER: Self = capability(FLOW_CAP_SUBTITLE_DECODER);
    /// Display Graph nodes; each runtime has its own capability besides.
    pub const DISPLAY_NODE: Self = capability(FLOW_CAP_DISPLAY_NODE);
    /// Nodes run by Flow's Metal 4 runtime (`Metal4ShaderNode`).
    pub const DISPLAY_NODE_METAL4: Self = capability(FLOW_CAP_DISPLAY_NODE_METAL4);
    /// A node's state for each plan: `NodeTextures::state`, read with `Metal4NodePass::state`.
    pub const DISPLAY_NODE_STATE: Self = capability(FLOW_CAP_DISPLAY_NODE_STATE);
    /// Samplers Flow's Metal 4 runtime links into a pass of its own (`Metal4SamplerNode`).
    pub const DISPLAY_SAMPLER_METAL4: Self = capability(FLOW_CAP_DISPLAY_SAMPLER_METAL4);
    /// Properties of the module's own: `ComponentRegistry::register_property`.
    pub const VOCABULARY_PROPERTY: Self = capability(FLOW_CAP_VOCABULARY_PROPERTY);
    /// Kinds of nodes users add to a list, each entry with its own arguments: `ComponentRegistry::register_node_type`.
    pub const NODE_TYPE: Self = capability(FLOW_CAP_NODE_TYPE);
    /// Node types of the Frame Graph (`NodeGraph::Frame`) and their `FilterNode`s; each runtime has its own capability
    /// besides.
    pub const FRAME_NODE: Self = capability(FLOW_CAP_FRAME_NODE);
    /// Frame Graph nodes run by Flow's Metal 4 runtime (`Metal4FilterNode`).
    pub const FRAME_NODE_METAL4: Self = capability(FLOW_CAP_FRAME_NODE_METAL4);
    /// `Metal4FilterNode`s that read neighboring frames or raise the frame rate: `window`, `passes_input_frames`, and
    /// `Metal4FramePass::frame` and `position`.
    pub const FRAME_NODE_WINDOW: Self = capability(FLOW_CAP_FRAME_NODE_WINDOW);

    /// Every capability above: the default of `FlowModule::USES`.
    pub const ALL: &'static [Self] = &[
        Self::MEDIA_SOURCE,
        Self::MEDIA_DEMUXER,
        Self::VIDEO_DECODER,
        Self::AUDIO_DECODER,
        Self::SUBTITLE_DECODER,
        Self::DISPLAY_NODE,
        Self::DISPLAY_NODE_METAL4,
        Self::DISPLAY_NODE_STATE,
        Self::DISPLAY_SAMPLER_METAL4,
        Self::VOCABULARY_PROPERTY,
        Self::NODE_TYPE,
        Self::FRAME_NODE,
        Self::FRAME_NODE_METAL4,
        Self::FRAME_NODE_WINDOW,
    ];
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum LogLevel {
    Debug,
    Info,
    Default,
    Error,
    Fault,
}

impl LogLevel {
    #[cfg(feature = "testing")]
    pub(crate) fn from_raw(raw: i32) -> Self {
        [Self::Debug, Self::Info, Self::Error, Self::Fault]
            .into_iter()
            .find(|level| level.raw() == raw)
            .unwrap_or(Self::Default)
    }

    fn raw(self) -> i32 {
        match self {
            Self::Debug => FLOW_LOG_DEBUG,
            Self::Info => FLOW_LOG_INFO,
            Self::Default => FLOW_LOG_DEFAULT,
            Self::Error => FLOW_LOG_ERROR,
            Self::Fault => FLOW_LOG_FAULT,
        }
    }
}

/// What Flow gives the module (`FlowHost`): its id, Flow's capabilities, its log, references it counts, and storage.
/// Valid for the life of the process; every method may be called on any thread.
#[derive(Clone, Copy)]
pub struct ModuleHost {
    /// The SDK's copy of Flow's struct, zero past the size Flow wrote; never freed, like Flow's.
    vtable: &'static FlowHost,
}

// Flow's functions may be called on any thread, and the copy is immutable.
unsafe impl Send for ModuleHost {}
unsafe impl Sync for ModuleHost {}

impl ModuleHost {
    /// Copies `host` as far as its writer sized it.
    ///
    /// # Safety
    /// `host` is a `FlowHost` valid for the life of the process.
    pub(crate) unsafe fn copying(host: *const FlowHost) -> Self {
        Self { vtable: Box::leak(Box::new(unsafe { FlowHost::read(host) })) }
    }

    /// The manifest's id. Every component id starts with it and a dot, e.g. `com.example.av1.decoder` for
    /// `com.example.av1`; registering any other fails.
    pub fn module_id(&self) -> &'static str {
        std::str::from_utf8(unsafe { bytes(self.vtable.module_id) }).unwrap_or_default()
    }

    /// The id of the module's component `name`: `module_id`, a dot, and `name`.
    pub fn component_id(&self, name: &str) -> String {
        format!("{}.{name}", self.module_id())
    }

    /// The capabilities Flow implements.
    pub fn capabilities(&self) -> impl Iterator<Item = Capability> {
        let list = unsafe { crate::abi::slice::<'static>(self.vtable.capabilities, self.vtable.capability_count) };
        list.iter().filter_map(|name| std::str::from_utf8(unsafe { bytes(*name) }).ok().map(Capability))
    }

    /// Whether Flow implements `capability`.
    pub fn supports(&self, capability: Capability) -> bool {
        self.capabilities().any(|name| name == capability)
    }

    /// Writes `message` to Flow's log, under the module's id.
    pub fn log(&self, level: LogLevel, message: &str) {
        if let Some(log) = self.vtable.log {
            unsafe { log(self.vtable.ctx, level.raw(), flow_str(message)) };
        }
    }

    /// A reference Flow counts, of count 1, that keeps `object` until the count drops to 0, when Flow drops it on any
    /// thread; e.g. a packet's owner. Panics outside a call from Flow on this thread, such as on a thread of the
    /// module's own: there use `make_reference_unchecked`.
    pub fn make_reference<T: Send + 'static>(&self, object: T) -> HostReference {
        assert!(in_flow_call(), "make_reference outside a call from Flow; see make_reference_unchecked");
        unsafe { self.make_reference_unchecked(object) }
    }

    /// `make_reference` on any thread.
    ///
    /// # Safety
    /// An object Flow holds (a factory, node, or object of the module's, or a `HostReference`) is alive for the whole
    /// call, so `FlowModule.destroy` has not run and cannot meanwhile.
    pub unsafe fn make_reference_unchecked<T: Send + 'static>(&self, object: T) -> HostReference {
        self.make_boxed_reference(Box::new(object))
    }

    fn make_boxed_reference<T: Send + 'static>(&self, object: Box<T>) -> HostReference {
        unsafe extern "C" fn release<T>(object: *mut c_void) {
            guard((), || drop(unsafe { Box::from_raw(object.cast::<T>()) }));
        }
        let make = self.vtable.ref_make.expect("every ABI 0 host has ref_make");
        let raw = unsafe { make(self.vtable.ctx, Box::into_raw(object).cast(), Some(release::<T>)) };
        HostReference { host: *self, raw: NonNull::new(raw).expect("ref_make returns a reference") }
    }

    /// `data` kept by a reference Flow counts, as a demuxer passes packet bytes: see `Packet::new`. Panics outside a
    /// call from Flow on this thread, as `make_reference` does.
    pub fn share_bytes<T: AsRef<[u8]> + Send + Sync + 'static>(&self, data: T) -> SharedBytes {
        assert!(in_flow_call(), "share_bytes outside a call from Flow; see share_bytes_unchecked");
        unsafe { self.share_bytes_unchecked(data) }
    }

    /// `share_bytes` on any thread.
    ///
    /// # Safety
    /// As for `make_reference_unchecked`.
    pub unsafe fn share_bytes_unchecked<T: AsRef<[u8]> + Send + Sync + 'static>(&self, data: T) -> SharedBytes {
        let data = Box::new(data);
        let bytes: &[u8] = (*data).as_ref();
        let (start, length) = (bytes.as_ptr(), bytes.len());
        SharedBytes { owner: self.make_boxed_reference(data), start, length }
    }

    /// The module's own directory, made on the first call, from the first activation on. Fails where Flow keeps no
    /// files for modules.
    pub fn storage_directory(&self) -> Result<PathBuf, ModuleError> {
        let directory = self
            .vtable
            .storage_directory
            .ok_or_else(|| ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow has no storage"))?;
        self.directory(directory)
    }

    /// The bundle's `Contents/Resources/`, e.g. for a metallib; fails if the bundle has none.
    pub fn resources_directory(&self) -> Result<PathBuf, ModuleError> {
        let directory = self
            .vtable
            .resources_directory
            .ok_or_else(|| ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow has no resources"))?;
        self.directory(directory)
    }

    /// The Metal library `<name>.metallib` in `resources_directory`, for `device`; without `name`, the only `.metallib`
    /// there, such as the one `flow-module build` compiles from `Shaders/`.
    pub fn make_shader_library(
        &self,
        device: &ProtocolObject<dyn MTLDevice>,
        name: Option<&str>,
    ) -> Result<Retained<ProtocolObject<dyn MTLLibrary>>, ModuleError> {
        let directory = self.resources_directory()?;
        let shown = directory.display();
        let mut libraries: Vec<String> = std::fs::read_dir(&directory)
            .into_iter()
            .flatten()
            .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
            .filter(|file| file.ends_with(".metallib"))
            .collect();
        libraries.sort();
        let has = libraries.join(", ");
        let file = match name {
            Some(name) => {
                let file = format!("{name}.metallib");
                if !libraries.contains(&file) {
                    let has = if has.is_empty() { String::new() } else { format!(" (has {has})") };
                    return Err(ModuleError::failed(format!("no {file} in {shown}{has}")));
                }
                file
            }
            None => match libraries.as_slice() {
                [only] => only.clone(),
                [] => return Err(ModuleError::failed(format!("no .metallib in {shown}"))),
                _ => return Err(ModuleError::failed(format!("{shown} has {has}; pass a name"))),
            },
        };
        let path = directory.join(file);
        let url = NSURL::fileURLWithPath(&NSString::from_str(&path.to_string_lossy()));
        device
            .newLibraryWithURL_error(&url)
            .map_err(|error| ModuleError::failed(format!("{}: {}", path.display(), error.localizedDescription())))
    }

    fn directory(
        &self,
        function: unsafe extern "C" fn(*mut c_void, *mut FlowStr, *mut FlowError) -> i32,
    ) -> Result<PathBuf, ModuleError> {
        let mut path = FlowStr::default();
        self.check(|error| unsafe { function(self.vtable.ctx, &mut path, error) })?;
        Ok(PathBuf::from(OsStr::from_bytes(unsafe { bytes(path) })))
    }

    // MARK: Errors

    /// Reports `failure` to Flow: its code, with its message set in `error`.
    pub(crate) fn fail(&self, error: *mut FlowError, failure: &ModuleError) -> i32 {
        self.set_error(error, &failure.message);
        failure.code.0
    }

    /// FlowHost.error_set.
    pub(crate) fn set_error(&self, error: *mut FlowError, message: &str) {
        if let (false, Some(set)) = (error.is_null(), self.vtable.error_set) {
            unsafe { set(self.vtable.ctx, error, flow_str(message)) };
        }
    }

    /// Runs a call to Flow that takes a `FlowError`; its code and message as an error, which it then frees.
    pub(crate) fn check(&self, body: impl FnOnce(*mut FlowError) -> i32) -> Result<(), ModuleError> {
        let mut error = FlowError::empty();
        let code = body(&mut error);
        let message = self.take_message(&mut error);
        if code == FLOW_OK { Ok(()) } else { Err(ModuleError::new(ErrorCode(code), message)) }
    }

    /// The message Flow set in an error the module passed, freed with FlowHost.error_clear.
    pub(crate) fn take_message(&self, error: &mut FlowError) -> String {
        if error.message.data.is_null() {
            return String::new();
        }
        let message = unsafe { string(error.message) };
        if let Some(clear) = self.vtable.error_clear {
            unsafe { clear(self.vtable.ctx, error) };
        }
        message
    }
}

/// A count of a reference Flow counts (`FlowRef`), such as a packet's owner: cloning it retains, dropping it releases.
pub struct HostReference {
    host: ModuleHost,
    raw: NonNull<FlowRef>,
}

// Flow counts references on any thread.
unsafe impl Send for HostReference {}
unsafe impl Sync for HostReference {}

impl HostReference {
    /// A count of `raw`, which the caller borrows.
    ///
    /// # Safety
    /// `raw` is a live reference of `host`, or NULL.
    pub(crate) unsafe fn retaining(host: ModuleHost, raw: *mut FlowRef) -> Option<Self> {
        let raw = NonNull::new(raw)?;
        if let Some(retain) = host.vtable.ref_retain {
            unsafe { retain(host.vtable.ctx, raw.as_ptr()) };
        }
        Some(Self { host, raw })
    }

    /// A count of `raw` the caller passes.
    ///
    /// # Safety
    /// `raw` is a live reference of `host` whose count the caller owns, or NULL.
    #[cfg(feature = "testing")]
    pub(crate) unsafe fn adopting(host: ModuleHost, raw: *mut FlowRef) -> Option<Self> {
        Some(Self { host, raw: NonNull::new(raw)? })
    }

    #[cfg(feature = "testing")]
    pub(crate) fn as_raw(&self) -> *mut FlowRef {
        self.raw.as_ptr()
    }

    /// The count, passed to Flow.
    pub(crate) fn into_raw(self) -> *mut FlowRef {
        let raw = self.raw.as_ptr();
        std::mem::forget(self);
        raw
    }
}

impl Clone for HostReference {
    fn clone(&self) -> Self {
        unsafe { Self::retaining(self.host, self.raw.as_ptr()) }.expect("a reference is not NULL")
    }
}

impl Drop for HostReference {
    fn drop(&mut self) {
        if let Some(release) = self.host.vtable.ref_release {
            unsafe { release(self.host.vtable.ctx, self.raw.as_ptr()) };
        }
    }
}

impl PartialEq for HostReference {
    fn eq(&self, other: &Self) -> bool {
        self.raw == other.raw
    }
}

impl Eq for HostReference {}

/// Bytes a `HostReference` keeps: valid while any clone lives, on any thread.
#[derive(Clone)]
pub struct SharedBytes {
    owner: HostReference,
    start: *const u8,
    length: usize,
}

// The bytes are immutable and kept by `owner`, which Flow counts on any thread.
unsafe impl Send for SharedBytes {}
unsafe impl Sync for SharedBytes {}

impl SharedBytes {
    /// `length` bytes at `start` that `owner` keeps.
    ///
    /// # Safety
    /// The bytes stay valid and unchanged while `owner` is counted.
    pub(crate) unsafe fn new(owner: HostReference, start: *const u8, length: usize) -> Self {
        Self { owner, start, length }
    }

    /// The reference that keeps the bytes.
    pub fn owner(&self) -> &HostReference {
        &self.owner
    }

    pub(crate) fn into_parts(self) -> (HostReference, *const u8, usize) {
        (self.owner, self.start, self.length)
    }
}

impl Deref for SharedBytes {
    type Target = [u8];

    fn deref(&self) -> &[u8] {
        if self.length == 0 { &[] } else { unsafe { std::slice::from_raw_parts(self.start, self.length) } }
    }
}
