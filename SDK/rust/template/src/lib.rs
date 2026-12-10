//! A Flow module written with the flow-module-sdk crate, whose documentation holds the rules.

use flow_module_sdk::*;

flow_module!(MyModuleModule);

pub struct MyModuleModule {
    host: ModuleHost,
}

impl FlowModule for MyModuleModule {
    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        Ok(Self { host })
    }

    fn activate(&mut self, _components: &ComponentRegistry) -> Result<(), ModuleError> {
        // Register components here, with ids from `self.host.component_id("name")`.
        self.host.log(LogLevel::Info, "activated");
        Ok(())
    }
}
