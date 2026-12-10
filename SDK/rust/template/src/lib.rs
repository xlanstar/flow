//! A Flow module written with the flow-module-sdk crate, whose documentation holds the rules.

use flow_module_sdk::*;

flow_module!(MyModule);

pub struct MyModule {
    host: ModuleHost,
}

impl FlowModule for MyModule {
    /// The capabilities of the components `activate` registers.
    const USES: &'static [Capability] = &[];

    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        Ok(Self { host })
    }

    fn activate(&mut self, _components: &ComponentRegistry) -> Result<(), ModuleError> {
        // Register components here, with ids that start with `self.host.module_id()` and a dot.
        self.host.log(LogLevel::Info, "activated");
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flow_module_sdk::sys::{FLOW_OK, FlowComponentRegistry, FlowError, FlowHost, FlowStr};
    use std::sync::Mutex;

    static LOGS: Mutex<Vec<String>> = Mutex::new(Vec::new());

    unsafe extern "C" fn log(_ctx: *mut std::ffi::c_void, _level: i32, message: FlowStr) {
        let bytes = unsafe { std::slice::from_raw_parts(message.data.cast::<u8>(), message.length as usize) };
        LOGS.lock().unwrap().push(String::from_utf8_lossy(bytes).into_owned());
    }

    /// Flow's calls, from a host that only logs and a registry that registers nothing.
    #[test]
    fn activates() {
        let host =
            Box::leak(Box::new(FlowHost { size: size_of::<FlowHost>() as u32, log: Some(log), ..Default::default() }));
        let mut module = flow_module_sdk::sys::FlowModule {
            size: size_of::<flow_module_sdk::sys::FlowModule>() as u32,
            ..Default::default()
        };
        let mut error = FlowError::default();
        unsafe {
            assert_eq!(flow_module_v0(host, &mut module, &mut error), FLOW_OK);
            assert_eq!(module.activate.unwrap()(module.ctx, &FlowComponentRegistry::default(), &mut error), FLOW_OK);
        }
        assert_eq!(*LOGS.lock().unwrap(), ["activated"]);
    }
}
