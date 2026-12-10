//! A Flow module over the C ABI of flow_module.h, declaring only what it uses; the header's comments hold the rules.

use std::ffi::{c_char, c_void};
use std::sync::atomic::{AtomicPtr, Ordering};

const FLOW_OK: i32 = 0;
const FLOW_LOG_INFO: i32 = 1;

#[repr(C)]
struct FlowStr {
    data: *const c_char,
    length: u64,
}

impl FlowStr {
    fn new(text: &'static str) -> Self {
        FlowStr { data: text.as_ptr().cast(), length: text.len() as u64 }
    }
}

/// FlowHost up to `log`: Flow's goes on, and the fields before `log` keep its offset.
#[repr(C)]
#[allow(dead_code)]
struct FlowHost {
    size: u32,
    ctx: *mut c_void,
    capabilities: *const FlowStr,
    capability_count: u32,
    log: unsafe extern "C" fn(ctx: *mut c_void, level: i32, message: FlowStr),
}

type Activate = unsafe extern "C" fn(ctx: *mut c_void, registry: *const c_void, error: *mut c_void) -> i32;

#[repr(C)]
#[allow(dead_code)]
struct FlowModule {
    size: u32,
    ctx: *mut c_void,
    uses: *const FlowStr,
    use_count: u32,
    activate: Option<Activate>,
    deactivate: Option<unsafe extern "C" fn(ctx: *mut c_void)>,
    destroy: Option<unsafe extern "C" fn(ctx: *mut c_void)>,
}

static HOST: AtomicPtr<FlowHost> = AtomicPtr::new(std::ptr::null_mut());

unsafe extern "C" fn activate(_ctx: *mut c_void, _registry: *const c_void, _error: *mut c_void) -> i32 {
    // Register components here through the registry (FlowComponentRegistry), with ids that start with
    // FlowHost.module_id and a dot, and list their capabilities in FlowModule.uses.
    let host = unsafe { &*HOST.load(Ordering::Acquire) };
    unsafe { (host.log)(host.ctx, FLOW_LOG_INFO, FlowStr::new("activated")) };
    FLOW_OK
}

/// The entry point: Flow calls it once, on the main thread.
///
/// # Safety
/// `host` is a `FlowHost` that lives as long as the process, and `module` a `FlowModule` valid during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn flow_module_v0(host: *const c_void, module: *mut c_void, _error: *mut c_void) -> i32 {
    HOST.store(host.cast_mut().cast(), Ordering::Release);
    unsafe { (*module.cast::<FlowModule>()).activate = Some(activate) };
    FLOW_OK
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    static LOGS: Mutex<Vec<String>> = Mutex::new(Vec::new());

    unsafe extern "C" fn log(_ctx: *mut c_void, _level: i32, message: FlowStr) {
        let bytes = unsafe { std::slice::from_raw_parts(message.data.cast::<u8>(), message.length as usize) };
        LOGS.lock().unwrap().push(String::from_utf8_lossy(bytes).into_owned());
    }

    #[test]
    fn activates() {
        let host = Box::leak(Box::new(FlowHost {
            size: size_of::<FlowHost>() as u32,
            ctx: std::ptr::null_mut(),
            capabilities: std::ptr::null(),
            capability_count: 0,
            log,
        }));
        let mut module: FlowModule = unsafe { std::mem::zeroed() };
        let error = std::ptr::null_mut();
        unsafe {
            assert_eq!(flow_module_v0(std::ptr::from_ref(host).cast(), std::ptr::from_mut(&mut module).cast(), error), FLOW_OK);
            assert_eq!(module.activate.unwrap()(module.ctx, std::ptr::null(), error), FLOW_OK);
        }
        assert_eq!(*LOGS.lock().unwrap(), ["activated"]);
    }
}
