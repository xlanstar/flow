//! Flow's calls, from `TestHost`, a fake Flow.

use flow_module_sdk::ModuleError;
use flow_module_sdk::testing::TestHost;
use my_module::MyModuleModule;

#[test]
fn activates() -> Result<(), ModuleError> {
    // The module id is flowmodule.json's, so ids that do not start with it fail here as in Flow.
    let host = TestHost::new::<MyModuleModule>()?;
    host.activate()?;
    assert_eq!(host.logs()[0].message, "activated");
    host.retire();
    assert!(host.is_destroyed() && host.live_references() == 0);
    Ok(())
}
