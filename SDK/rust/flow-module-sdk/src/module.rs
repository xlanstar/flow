use crate::abi::{AbiStruct, flow_str, guard, into_context, report};
use crate::error::ModuleError;
use crate::host::{Capability, ModuleHost};
use crate::registry::ComponentRegistry;
use flow_module_sdk_sys::{FLOW_ERROR_FAILED, FLOW_OK, FlowComponentRegistry, FlowError, FlowHost, FlowStr};
use std::ffi::c_void;
use std::panic::{AssertUnwindSafe, catch_unwind};

/// A third-party module (`FlowModule` in flow_module.h), exported with `flow_module!`. Flow makes it once per process
/// through the entry point, then activates and deactivates it on the main thread; when the module is retired, Flow drops
/// it on any thread, after every factory, object, and reference made from it is gone.
pub trait FlowModule: Send + Sized + 'static {
    /// The capabilities the module uses; only those Flow also lists can be registered. Every one the SDK knows by
    /// default; list them to leave some out or to add an `x-` capability.
    const USES: &'static [Capability] = Capability::ALL;
    /// From the entry point, on the main thread, once per process. Fail with `ErrorCode::INCOMPATIBLE` if `host` lacks a
    /// capability the module needs.
    fn new(host: ModuleHost) -> Result<Self, ModuleError>;
    /// Registers everything through `components`. Called again after `deactivate` when re-enabled.
    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError>;
    /// Releases module-level state; Flow revokes the registrations.
    fn deactivate(&mut self) {}
}

/// Exports `flow_module_v0`, the entry point of ABI major 0, for a `FlowModule` type: `flow_module!(MyModule);`.
#[macro_export]
macro_rules! flow_module {
    ($module:ty) => {
        /// The entry point of ABI major 0, which Flow calls once, on the main thread.
        ///
        /// # Safety
        /// Flow's arguments, as flow_module.h describes them.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn flow_module_v0(
            host: *const $crate::sys::FlowHost,
            module: *mut $crate::sys::FlowModule,
            error: *mut $crate::sys::FlowError,
        ) -> i32 {
            unsafe { $crate::entry::<$module>(host, module, error) }
        }
    };
}

/// What `flow_module!` expands to: makes `M` and fills `module`.
///
/// # Safety
/// Flow's arguments: `host` valid for the life of the process, `module` and `error` during the call.
#[doc(hidden)]
pub unsafe fn entry<M: FlowModule>(
    host: *const FlowHost,
    module: *mut flow_module_sdk_sys::FlowModule,
    error: *mut FlowError,
) -> i32 {
    if host.is_null() || module.is_null() {
        return FLOW_ERROR_FAILED;
    }
    let host = unsafe { ModuleHost::copying(host) };
    report(&host, error, || {
        let made = M::new(host)?;
        unsafe { module_vtable(made, host).write(module) };
        Ok(FLOW_OK)
    })
}

struct ModuleBridge<M> {
    module: M,
    host: ModuleHost,
}

/// The FlowModule, whose `destroy` drops the module. `uses` stays valid while the module is loaded, so it is never
/// freed, like the image.
fn module_vtable<M: FlowModule>(module: M, host: ModuleHost) -> flow_module_sdk_sys::FlowModule {
    unsafe extern "C" fn activate<M: FlowModule>(
        ctx: *mut c_void,
        registry: *const FlowComponentRegistry,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &mut *ctx.cast::<ModuleBridge<M>>() };
        report(&bridge.host, error, || {
            if registry.is_null() {
                return Err(ModuleError::failed("no registry"));
            }
            bridge.module.activate(&unsafe { ComponentRegistry::new(registry, bridge.host, M::USES) })?;
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn deactivate<M: FlowModule>(ctx: *mut c_void) {
        guard((), || unsafe { &mut *ctx.cast::<ModuleBridge<M>>() }.module.deactivate());
    }
    /// Not `guard`: no call from Flow may make a reference once FlowModule.destroy runs.
    unsafe extern "C" fn destroy<M: FlowModule>(ctx: *mut c_void) {
        let _ = catch_unwind(AssertUnwindSafe(|| drop(unsafe { Box::from_raw(ctx.cast::<ModuleBridge<M>>()) })));
    }
    let uses: &'static [FlowStr] = Vec::leak(M::USES.iter().map(|capability| flow_str(capability.0)).collect());
    flow_module_sdk_sys::FlowModule {
        ctx: into_context(ModuleBridge { module, host }),
        uses: uses.as_ptr(),
        use_count: uses.len() as u32,
        activate: Some(activate::<M>),
        deactivate: Some(deactivate::<M>),
        destroy: Some(destroy::<M>),
        ..flow_module_sdk_sys::FlowModule::empty()
    }
}
