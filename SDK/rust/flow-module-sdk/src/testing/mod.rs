//! A fake Flow for a module's tests (feature `testing`, enabled in `[dev-dependencies]`): `TestHost` makes the module
//! through its entry point, activates it, and drives the components it registers through flow_module.h as Flow does,
//! so `cargo test` checks a module without Flow.
//!
//! ```no_run
//! # use flow_module_sdk::*;
//! # struct Hello;
//! # impl FlowModule for Hello {
//! #     fn new(_host: ModuleHost) -> Result<Self, ModuleError> { Ok(Hello) }
//! #     fn activate(&mut self, _components: &ComponentRegistry) -> Result<(), ModuleError> { Ok(()) }
//! # }
//! use flow_module_sdk::testing::TestHost;
//!
//! # fn main() -> Result<(), ModuleError> {
//! let host = TestHost::new::<Hello>()?;
//! host.activate()?;
//! let source = host.open("hello://world")?;
//! let mut bytes = [0; 8];
//! assert_eq!(source.read(&mut bytes, 0)?, 5);
//! # Ok(())
//! # }
//! ```

mod decoders;
mod media;
mod node;

pub use decoders::{
    PcmWrite, SubtitleBitmap, SubtitleEvent, TestAudioDecoder, TestAudioDecoderFactory, TestSubtitleDecoder,
    TestSubtitleDecoderFactory, TestVideoDecoder, TestVideoDecoderFactory,
};
pub use media::{TestDemuxer, TestDemuxerFactory, TestMediaSource, TestMediaSourceFactory};
pub use node::{TestDisplayNode, TestFilterNode, TestNodeType};

use crate::abi::{AbiStruct, bytes, flow_str, slice, string};
use crate::error::{ErrorCode, ModuleError};
use crate::host::{Capability, LogLevel, ModuleHost};
use crate::module::{FlowModule, entry};
use crate::packet::Packet;
use crate::property::PropertyDescriptor;
use crate::registry::ComponentVTable;
use flow_module_sdk_sys::*;
use std::ffi::{OsString, c_void};
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError, Weak};
use std::thread::{self, ThreadId};

/// What `FlowHost.log` received.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct LogEntry {
    pub level: LogLevel,
    pub message: String,
}

/// A fake Flow for one module. Registration follows Flow's rules and words its refusals as Flow does: on the thread that
/// made the host (Flow's main thread), only while active, only capabilities both sides list, only ids that start with
/// the module's id and a dot.
pub struct TestHost {
    shared: Arc<Shared>,
    module: flow_module_sdk_sys::FlowModule,
    registry: &'static FlowComponentRegistry,
    destroyed: Arc<AtomicBool>,
}

/// What `TestHost::builder` sets before loading the module.
#[derive(Debug, Clone)]
pub struct TestHostBuilder {
    module_id: Option<String>,
    capabilities: Vec<Capability>,
    storage: Option<PathBuf>,
    resources: Option<PathBuf>,
}

impl TestHostBuilder {
    /// `FlowHost.module_id`; by default the `id` of `flowmodule.json` in the package's directory (`CARGO_MANIFEST_DIR`),
    /// so the tests check the manifest against the module's component ids.
    pub fn module_id(mut self, id: impl Into<String>) -> Self {
        self.module_id = Some(id.into());
        self
    }

    /// Flow's capabilities, `Capability::ALL` by default: fewer to act as an older Flow.
    pub fn capabilities(mut self, capabilities: &[Capability]) -> Self {
        self.capabilities = capabilities.to_vec();
        self
    }

    /// The directory `ModuleHost::storage_directory` makes and returns; none by default.
    pub fn storage(mut self, directory: impl Into<PathBuf>) -> Self {
        self.storage = Some(directory.into());
        self
    }

    /// What `ModuleHost::resources_directory` returns, as the bundle's `Contents/Resources/`; none by default.
    pub fn resources(mut self, directory: impl Into<PathBuf>) -> Self {
        self.resources = Some(directory.into());
        self
    }

    /// Makes `M` through its entry point, as Flow loads a module.
    pub fn load<M: FlowModule>(self) -> Result<TestHost, ModuleError> {
        let module_id = match self.module_id {
            Some(id) => id,
            None => manifest_module_id(std::env::var_os("CARGO_MANIFEST_DIR"))?,
        };
        let state: &'static HostState = Box::leak(Box::new(HostState {
            logs: Mutex::new(Vec::new()),
            references: AtomicUsize::new(0),
            lifetime: OnceLock::new(),
            storage: self.storage,
            storage_path: OnceLock::new(),
            resources: self.resources.map(|path| leak(&path.to_string_lossy())),
        }));
        let flow: &'static FlowHost = Box::leak(Box::new(state.vtable(&module_id, &self.capabilities)));
        let mut module = flow_module_sdk_sys::FlowModule::empty();
        checked(|error| unsafe { entry::<M>(flow, &mut module, error) })?;
        let uses: &'static [FlowStr] = unsafe { slice(module.uses, module.use_count) };
        let uses = uses.iter().filter_map(|name| std::str::from_utf8(unsafe { bytes(*name) }).ok().map(Capability));
        let destroyed = Arc::new(AtomicBool::new(false));
        let lifetime = Arc::new(ModuleLifetime { module, destroyed: destroyed.clone() });
        let _ = state.lifetime.set(Arc::downgrade(&lifetime));
        let shared = Arc::new(Shared {
            module_id,
            capabilities: self.capabilities,
            uses: uses.collect(),
            thread: thread::current().id(),
            active: AtomicBool::new(false),
            components: Mutex::new(Components::default()),
            properties: Mutex::new(Vec::new()),
            lifetime: Mutex::new(Some(lifetime)),
            host: unsafe { ModuleHost::copying(flow) },
            state,
        });
        let registry = Box::leak(Box::new(registry_vtable(Arc::downgrade(&shared))));
        Ok(TestHost { shared, module, registry, destroyed })
    }
}

/// The `id` of `flowmodule.json` in `directory`, the package's.
fn manifest_module_id(directory: Option<OsString>) -> Result<String, ModuleError> {
    let directory = directory.ok_or_else(|| ModuleError::failed("CARGO_MANIFEST_DIR is not set; pass module_id"))?;
    let manifest = Path::new(&directory).join("flowmodule.json");
    let data = std::fs::read(&manifest)
        .map_err(|_| ModuleError::failed(format!("no {}; pass module_id", manifest.display())))?;
    let json: serde_json::Value = serde_json::from_slice(&data).unwrap_or_default();
    let id = json.get("id").and_then(serde_json::Value::as_str);
    id.map(str::to_owned).ok_or_else(|| ModuleError::failed(format!("{} has no id", manifest.display())))
}

impl TestHost {
    /// Makes `M` with the defaults of `builder`.
    pub fn new<M: FlowModule>() -> Result<Self, ModuleError> {
        Self::builder().load::<M>()
    }

    pub fn builder() -> TestHostBuilder {
        TestHostBuilder { module_id: None, capabilities: Capability::ALL.to_vec(), storage: None, resources: None }
    }

    /// `FlowHost.module_id`: the manifest's id.
    pub fn module_id(&self) -> &str {
        &self.shared.module_id
    }

    /// The capabilities the module lists in `FlowModule::USES`.
    pub fn uses(&self) -> &[Capability] {
        &self.shared.uses
    }

    pub fn is_active(&self) -> bool {
        self.shared.active.load(Ordering::Relaxed)
    }

    /// `FlowModule.activate`: the module registers its components.
    pub fn activate(&self) -> Result<(), ModuleError> {
        if self.shared.lifetime().is_none() {
            return Err(ModuleError::failed("the module is retired"));
        }
        if self.shared.active.swap(true, Ordering::Relaxed) {
            return Ok(());
        }
        let activate = self.module.activate.expect("the SDK sets activate");
        let result = checked(|error| unsafe { activate(self.module.ctx, self.registry, error) });
        if result.is_err() {
            self.shared.revoke();
        }
        result
    }

    /// `FlowModule.deactivate`; registrations are revoked and the components released.
    pub fn deactivate(&self) {
        if self.is_active() {
            if let Some(deactivate) = self.module.deactivate {
                unsafe { deactivate(self.module.ctx) };
            }
            self.shared.revoke();
        }
    }

    /// As when the module is uninstalled: deactivates it, and lets `FlowModule.destroy` run once everything made from
    /// it is released.
    pub fn retire(&self) {
        self.deactivate();
        let lifetime = self.shared.lifetime.lock().unwrap_or_else(PoisonError::into_inner).take();
        drop(lifetime);
    }

    /// `FlowModule.destroy` ran: after `retire`, once every component, object, and reference made from the module was
    /// released.
    pub fn is_destroyed(&self) -> bool {
        self.destroyed.load(Ordering::Acquire)
    }

    /// What the module logged, oldest first.
    pub fn logs(&self) -> Vec<LogEntry> {
        self.shared.state.logs.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// References from `FlowHost.ref_make` not released yet.
    pub fn live_references(&self) -> usize {
        self.shared.state.references.load(Ordering::Acquire)
    }

    /// Opens `url` as Flow does: with each media source of its scheme in turn, until one opens it.
    pub fn open(&self, url: &str) -> Result<TestMediaSource, ModuleError> {
        self.shared.open(url)
    }

    /// The properties of the current activation, in registration order, as Flow read them.
    pub fn properties(&self) -> Vec<PropertyDescriptor> {
        self.shared.properties().clone()
    }

    /// The registered property named `ModuleHost::component_id(name)`, e.g. `"strength"` for `com.example.hello.strength`.
    pub fn property(&self, name: &str) -> Option<PropertyDescriptor> {
        let name = self.shared.host.component_id(name);
        self.properties().into_iter().find(|property| property.name == name)
    }

    #[cfg(test)]
    pub(crate) fn module_host(&self) -> ModuleHost {
        self.shared.host
    }

    /// A packet of `bytes` on `track_index` for a decoder, as Flow's own demuxers make them: a keyframe with no times,
    /// followed by 64 zeroed bytes of padding, owned by Flow.
    pub fn packet(&self, track_index: i32, bytes: &[u8]) -> Packet {
        const PADDING: usize = 64;
        let mut data = bytes.to_vec();
        data.resize(bytes.len() + PADDING, 0);
        // This host is Flow, which may count references at any time.
        let mut packet = Packet::new(track_index, unsafe { self.shared.host.share_bytes_unchecked(data) }, PADDING);
        packet.is_keyframe = true;
        packet
    }
}

// MARK: Host

/// What `FlowHost.ctx` points to. Never freed, like Flow's: the module may call its host at any time.
struct HostState {
    logs: Mutex<Vec<LogEntry>>,
    references: AtomicUsize,
    /// What each reference holds, from the entry point's return on.
    lifetime: OnceLock<Weak<ModuleLifetime>>,
    storage: Option<PathBuf>,
    storage_path: OnceLock<&'static str>,
    resources: Option<&'static str>,
}

/// `text`, never freed.
fn leak(text: &str) -> &'static str {
    Box::leak(text.to_owned().into_boxed_str())
}

impl HostState {
    fn vtable(&'static self, module_id: &str, capabilities: &[Capability]) -> FlowHost {
        let names: &'static [FlowStr] =
            Vec::leak(capabilities.iter().map(|capability| flow_str(capability.0)).collect());
        FlowHost {
            ctx: ptr::from_ref(self).cast_mut().cast(),
            capabilities: names.as_ptr(),
            capability_count: names.len() as u32,
            log: Some(log),
            error_set: Some(error_set),
            ref_make: Some(ref_make),
            ref_retain: Some(ref_retain),
            ref_release: Some(ref_release),
            error_clear: Some(error_clear),
            storage_directory: Some(storage_directory),
            resources_directory: Some(resources_directory),
            module_id: flow_str(leak(module_id)),
            ..FlowHost::empty()
        }
    }

    /// # Safety
    /// `ctx` is a `FlowHost.ctx` this host set.
    unsafe fn from<'a>(ctx: *mut c_void) -> &'a Self {
        unsafe { &*ctx.cast::<Self>() }
    }
}

unsafe extern "C" fn log(ctx: *mut c_void, level: i32, message: FlowStr) {
    let entry = LogEntry { level: LogLevel::from_raw(level), message: unsafe { string(message) } };
    unsafe { HostState::from(ctx) }.logs.lock().unwrap_or_else(PoisonError::into_inner).push(entry);
}

/// Sets `message` in `error`, freeing the one set before.
fn set_error(error: *mut FlowError, message: &str) {
    if error.is_null() || unsafe { (*error).size } < size_of::<FlowError>() as u32 {
        return;
    }
    let error = unsafe { &mut *error };
    take_message(error);
    let copy: &mut [u8] = Box::leak(message.as_bytes().into());
    error.message = FlowStr { data: copy.as_ptr().cast(), length: copy.len() as u64 };
}

/// The message `set_error` set, freed and cleared.
fn take_message(error: &mut FlowError) -> String {
    let message = unsafe { string(error.message) };
    if !error.message.data.is_null() {
        let copy =
            ptr::slice_from_raw_parts_mut(error.message.data.cast_mut().cast::<u8>(), error.message.length as usize);
        drop(unsafe { Box::from_raw(copy) });
    }
    error.message = FlowStr::default();
    message
}

unsafe extern "C" fn error_set(_ctx: *mut c_void, error: *mut FlowError, message: FlowStr) {
    set_error(error, &unsafe { string(message) });
}

unsafe extern "C" fn error_clear(_ctx: *mut c_void, error: *mut FlowError) {
    if let Some(error) = unsafe { error.as_mut() } {
        take_message(error);
    }
}

/// A FlowRef from `ref_make`: releases the module's object when the last count goes, then its hold on the module.
struct Reference {
    count: AtomicUsize,
    object: *mut c_void,
    release: Option<unsafe extern "C" fn(*mut c_void)>,
    state: &'static HostState,
    _lifetime: Option<Arc<ModuleLifetime>>,
}

unsafe extern "C" fn ref_make(
    ctx: *mut c_void,
    object: *mut c_void,
    release: Option<unsafe extern "C" fn(*mut c_void)>,
) -> *mut FlowRef {
    let state = unsafe { HostState::from(ctx) };
    state.references.fetch_add(1, Ordering::AcqRel);
    let lifetime = state.lifetime.get().and_then(Weak::upgrade);
    let reference = Reference { count: AtomicUsize::new(1), object, release, state, _lifetime: lifetime };
    Box::into_raw(Box::new(reference)).cast()
}

unsafe extern "C" fn ref_retain(_ctx: *mut c_void, reference: *mut FlowRef) {
    unsafe { &*reference.cast::<Reference>() }.count.fetch_add(1, Ordering::Relaxed);
}

unsafe extern "C" fn ref_release(_ctx: *mut c_void, reference: *mut FlowRef) {
    let counted = reference.cast::<Reference>();
    if unsafe { &*counted }.count.fetch_sub(1, Ordering::AcqRel) == 1 {
        let reference = unsafe { Box::from_raw(counted) };
        if let Some(release) = reference.release {
            unsafe { release(reference.object) };
        }
        reference.state.references.fetch_sub(1, Ordering::AcqRel);
    }
}

unsafe extern "C" fn storage_directory(ctx: *mut c_void, path: *mut FlowStr, error: *mut FlowError) -> i32 {
    let state = unsafe { HostState::from(ctx) };
    let Some(storage) = &state.storage else {
        set_error(error, "no storage");
        return FLOW_ERROR_FAILED;
    };
    if let Err(failure) = std::fs::create_dir_all(storage) {
        set_error(error, &failure.to_string());
        return FLOW_ERROR_FAILED;
    }
    let text = state.storage_path.get_or_init(|| leak(&storage.to_string_lossy()));
    unsafe { path.write(flow_str(text)) };
    FLOW_OK
}

unsafe extern "C" fn resources_directory(ctx: *mut c_void, path: *mut FlowStr, error: *mut FlowError) -> i32 {
    let Some(resources) = unsafe { HostState::from(ctx) }.resources else {
        set_error(error, "the bundle has no Contents/Resources");
        return FLOW_ERROR_FAILED;
    };
    unsafe { path.write(flow_str(resources)) };
    FLOW_OK
}

/// Runs a module function that takes a `FlowError`: its code and the message it set, which this frees.
fn call(body: impl FnOnce(*mut FlowError) -> i32) -> (i32, String) {
    let mut error = FlowError::empty();
    let code = body(&mut error);
    (code, take_message(&mut error))
}

/// `call` for a function that returns `FLOW_OK` or an error.
fn checked(body: impl FnOnce(*mut FlowError) -> i32) -> Result<(), ModuleError> {
    match call(body) {
        (FLOW_OK, _) => Ok(()),
        (code, message) => Err(ModuleError::new(ErrorCode(code), message)),
    }
}

// MARK: Module

/// Calls `FlowModule.destroy` once the module is retired and every component, object, and reference made from it is
/// gone, as each holds this.
struct ModuleLifetime {
    module: flow_module_sdk_sys::FlowModule,
    destroyed: Arc<AtomicBool>,
}

// The ABI lets FlowModule.destroy run on any thread.
unsafe impl Send for ModuleLifetime {}
unsafe impl Sync for ModuleLifetime {}

impl Drop for ModuleLifetime {
    fn drop(&mut self) {
        if let Some(destroy) = self.module.destroy {
            unsafe { destroy(self.module.ctx) };
        }
        self.destroyed.store(true, Ordering::Release);
    }
}

/// A vtable the module made: destroyed when dropped, holding the module's lifetime and its maker until then.
struct ModuleObject<V: ComponentVTable> {
    vtable: V,
    lifetime: Arc<ModuleLifetime>,
    /// The factory that made the object, e.g. a node's FlowNodeType, dropped after the object's `destroy`.
    _maker: Option<Arc<dyn std::any::Any + Send + Sync>>,
}

// The ABI lets the vtable's functions run on the threads its rules name, which the wrappers' methods keep.
unsafe impl<V: ComponentVTable> Send for ModuleObject<V> {}
unsafe impl<V: ComponentVTable> Sync for ModuleObject<V> {}

impl<V: ComponentVTable> ModuleObject<V> {
    fn new(vtable: V, lifetime: Arc<ModuleLifetime>) -> Arc<Self> {
        Arc::new(Self { vtable, lifetime, _maker: None })
    }
}

impl<V: ComponentVTable> Drop for ModuleObject<V> {
    fn drop(&mut self) {
        self.vtable.destroy();
    }
}

/// What the host, the registry, and the wrappers that open URLs share.
struct Shared {
    module_id: String,
    /// What `FlowHost.capabilities` lists.
    capabilities: Vec<Capability>,
    uses: Vec<Capability>,
    thread: ThreadId,
    active: AtomicBool,
    components: Mutex<Components>,
    /// Those of the current activation, in registration order, as Flow read them.
    properties: Mutex<Vec<PropertyDescriptor>>,
    /// The host's own hold on the module, until `retire`.
    lifetime: Mutex<Option<Arc<ModuleLifetime>>>,
    /// The SDK's view of this host, for the SDK's wrappers of what it passes the module.
    host: ModuleHost,
    state: &'static HostState,
}

impl Shared {
    fn components(&self) -> MutexGuard<'_, Components> {
        self.components.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn lifetime(&self) -> Option<Arc<ModuleLifetime>> {
        self.lifetime.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    fn revoke(&self) {
        self.active.store(false, Ordering::Relaxed);
        // Released outside the lock: a component's destroy may call the module, which may call this host.
        let components = std::mem::take(&mut *self.components());
        drop(components);
        self.properties().clear();
    }

    fn properties(&self) -> MutexGuard<'_, Vec<PropertyDescriptor>> {
        self.properties.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn open(&self, url: &str) -> Result<TestMediaSource, ModuleError> {
        let scheme = url.split_once(':').map_or("", |(scheme, _)| scheme).to_ascii_lowercase();
        let mut failure = ModuleError::failed(format!("no media source for {scheme}:"));
        let factories = self.components().media_sources.clone();
        for factory in factories.iter().filter(|factory| factory.schemes.contains(&scheme)) {
            match factory.open(url) {
                Ok(source) => return Ok(source),
                Err(error) => failure = error,
            }
        }
        Err(failure)
    }

    /// Why `capability` cannot be registered, as Flow words it; `None` if Flow and the module both list it.
    fn refusal(&self, capability: Capability) -> Option<ModuleError> {
        let flow = self.capabilities.contains(&capability);
        if flow && self.uses.contains(&capability) {
            return None;
        }
        Some(ModuleError::new(
            ErrorCode::INCOMPATIBLE,
            if flow {
                format!(
                    "{} is not in the module's uses; add it (C: FlowModule.uses, Swift: uses, Rust: USES)",
                    capability.0
                )
            } else {
                format!("Flow lacks {}", capability.0)
            },
        ))
    }

    /// Flow's checks of a registration but the component's own.
    fn check(&self, capability: Capability, id: &str) -> Result<Arc<ModuleLifetime>, ModuleError> {
        self.check_active(capability)?;
        if id.is_empty() {
            return Err(ModuleError::failed("a component without an id"));
        }
        let prefix = format!("{}.", self.module_id);
        if !id.starts_with(&prefix) || id.len() == prefix.len() {
            return Err(ModuleError::failed(format!(
                "component id \"{id}\" must start with \"{prefix}\" (the manifest's id and a dot)"
            )));
        }
        self.lifetime().ok_or_else(|| ModuleError::new(ErrorCode::REVOKED, "the module is retired"))
    }

    /// The thread, the activation, and `capability` on both sides.
    fn check_active(&self, capability: Capability) -> Result<(), ModuleError> {
        if thread::current().id() != self.thread {
            return Err(ModuleError::failed("registry called off the thread that made the TestHost"));
        }
        if !self.active.load(Ordering::Relaxed) {
            return Err(ModuleError::new(ErrorCode::REVOKED, "the module is deactivated"));
        }
        self.refusal(capability).map_or(Ok(()), Err)
    }

    /// `register_property`, as Flow's registry does.
    fn register_property(&self, json: &str) -> Result<(), ModuleError> {
        self.check_active(Capability::VOCABULARY_PROPERTY)?;
        let property = PropertyDescriptor::from_abi_json(json, &format!("{}.", self.module_id))?;
        let mut properties = self.properties();
        if properties.iter().any(|registered| registered.name == property.name) {
            return Err(ModuleError::new(ErrorCode::DUPLICATE, format!("{} is registered", property.name)));
        }
        properties.push(property);
        Ok(())
    }
}

/// FlowComponentRegistry.register_property.
///
/// # Safety
/// Flow's arguments, as flow_module.h describes them; `ctx` is the registry's.
unsafe extern "C" fn register_property(ctx: *mut c_void, descriptor: FlowStr, error: *mut FlowError) -> i32 {
    let Some(shared) = unsafe { &*ctx.cast::<Weak<Shared>>() }.upgrade() else { return FLOW_ERROR_REVOKED };
    match shared.register_property(&unsafe { string(descriptor) }) {
        Ok(()) => FLOW_OK,
        Err(failure) => {
            set_error(error, &failure.message);
            failure.code.0
        }
    }
}

// MARK: Registry

/// A component the module registers, as Flow read it: its id, its URL schemes (lowercased), and its vtable.
struct Registration<V> {
    id: String,
    schemes: Vec<String>,
    vtable: V,
    lifetime: Arc<ModuleLifetime>,
}

/// A wrapper of a kind of component the module registers.
trait Component: Sized {
    type VTable: AbiStruct + ComponentVTable;
    const CAPABILITY: Capability;

    fn id(&self) -> &str;
    /// Fails, leaving the vtable to the module, if Flow would refuse it.
    fn new(registration: Registration<Self::VTable>, shared: &Arc<Shared>) -> Result<Self, ModuleError>;
    fn list(components: &mut Components) -> &mut Vec<Arc<Self>>;
}

/// One `register_*` of FlowComponentRegistry: reports a refusal in `error`, in which case the module keeps the vtable.
///
/// # Safety
/// Flow's arguments, as flow_module.h describes them; `ctx` is the registry's.
unsafe fn register<C: Component>(
    ctx: *mut c_void,
    info: *const FlowComponentInfo,
    vtable: *const C::VTable,
    error: *mut FlowError,
) -> i32 {
    let Some(shared) = unsafe { &*ctx.cast::<Weak<Shared>>() }.upgrade() else { return FLOW_ERROR_REVOKED };
    if info.is_null() || vtable.is_null() {
        set_error(error, "no info or vtable");
        return FLOW_ERROR_FAILED;
    }
    let info = unsafe { FlowComponentInfo::read(info) };
    let id = unsafe { string(info.id) };
    let schemes = unsafe { slice(info.schemes, info.scheme_count) };
    let schemes = schemes.iter().map(|scheme| unsafe { string(*scheme) }.to_ascii_lowercase()).collect();
    let added = shared.check(C::CAPABILITY, &id).and_then(|lifetime| {
        let vtable = unsafe { C::VTable::read(vtable) };
        C::new(Registration { id, schemes, vtable, lifetime }, &shared)
    });
    match added {
        Ok(component) => {
            C::list(&mut shared.components()).push(Arc::new(component));
            FLOW_OK
        }
        Err(failure) => {
            set_error(error, &failure.message);
            failure.code.0
        }
    }
}

macro_rules! components {
    ($($list:ident, $one:ident, $register:ident: $type:ty;)*) => {
        #[derive(Default)]
        struct Components {
            $($list: Vec<Arc<$type>>,)*
        }

        $(unsafe extern "C" fn $register(
            ctx: *mut c_void,
            info: *const FlowComponentInfo,
            vtable: *const <$type as Component>::VTable,
            error: *mut FlowError,
        ) -> i32 {
            unsafe { register::<$type>(ctx, info, vtable, error) }
        })*

        /// The registry the module registers through, never freed as the module may keep it.
        fn registry_vtable(shared: Weak<Shared>) -> FlowComponentRegistry {
            FlowComponentRegistry {
                ctx: Box::into_raw(Box::new(shared)).cast(),
                $($register: Some($register),)*
                register_property: Some(register_property),
                ..FlowComponentRegistry::empty()
            }
        }

        impl TestHost {$(
            /// Those of the current activation, in registration order.
            pub fn $list(&self) -> Vec<Arc<$type>> {
                self.shared.components().$list.clone()
            }

            /// The registered one of id `ModuleHost::component_id(name)`, e.g. `"source"` for `com.example.hello.source`.
            pub fn $one(&self, name: &str) -> Option<Arc<$type>> {
                let id = self.shared.host.component_id(name);
                self.$list().into_iter().find(|component| component.id() == id)
            }
        )*}
    };
}

components! {
    media_sources, media_source, register_media_source: TestMediaSourceFactory;
    demuxers, demuxer, register_demuxer: TestDemuxerFactory;
    video_decoders, video_decoder, register_video_decoder: TestVideoDecoderFactory;
    audio_decoders, audio_decoder, register_audio_decoder: TestAudioDecoderFactory;
    subtitle_decoders, subtitle_decoder, register_subtitle_decoder: TestSubtitleDecoderFactory;
    display_nodes, display_node, register_display_node: TestDisplayNode;
    node_types, node_type, register_node_type: TestNodeType;
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::registry::ComponentRegistry;

    /// Registers nothing: a host for the bridges' own tests.
    pub(crate) struct Empty;

    impl FlowModule for Empty {
        fn new(_host: ModuleHost) -> Result<Self, ModuleError> {
            Ok(Self)
        }

        fn activate(&mut self, _components: &ComponentRegistry) -> Result<(), ModuleError> {
            Ok(())
        }
    }

    pub(crate) fn module_host() -> ModuleHost {
        TestHost::builder().module_id("com.example.test").load::<Empty>().unwrap().module_host()
    }

    #[test]
    fn module_id_comes_from_the_packages_manifest() {
        let directory = std::env::temp_dir().join(format!("flow-module-sdk-manifest-{}", std::process::id()));
        std::fs::create_dir_all(&directory).unwrap();
        let manifest = directory.join("flowmodule.json");
        let missing = ModuleError::failed(format!("no {}; pass module_id", manifest.display()));
        assert_eq!(manifest_module_id(Some(directory.clone().into())), Err(missing));
        std::fs::write(&manifest, r#"{"id": "com.example.hello", "name": "Hello"}"#).unwrap();
        assert_eq!(manifest_module_id(Some(directory.clone().into())), Ok("com.example.hello".into()));
        std::fs::write(&manifest, r#"{"name": "Hello"}"#).unwrap();
        let no_id = ModuleError::failed(format!("{} has no id", manifest.display()));
        assert_eq!(manifest_module_id(Some(directory.clone().into())), Err(no_id));
        let unset = ModuleError::failed("CARGO_MANIFEST_DIR is not set; pass module_id");
        assert_eq!(manifest_module_id(None), Err(unset));
        std::fs::remove_dir_all(directory).unwrap();
    }
}
