//! Properties as Flow registers them, through `testing::TestHost`.

use flow_module_sdk::testing::TestHost;
use flow_module_sdk::*;
use std::cell::RefCell;

const MODULE_ID: &str = "com.example.test";

thread_local! {
    /// The registry `Keeper` activated with.
    static REGISTRY: RefCell<Option<ComponentRegistry>> = const { RefCell::new(None) };
}

/// Registers nothing in `activate` and keeps its registry, for the tests to register through.
struct Keeper;

impl FlowModule for Keeper {
    const USES: &'static [Capability] = &[Capability::VOCABULARY_PROPERTY];

    fn new(_host: ModuleHost) -> Result<Self, ModuleError> {
        Ok(Self)
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        REGISTRY.set(Some(components.clone()));
        Ok(())
    }
}

fn register(property: PropertyDescriptor) -> Result<(), ModuleError> {
    REGISTRY.with_borrow(|registry| registry.as_ref().expect("activated").register_property(property))
}

fn property(name: &str, kind: PropertyKind) -> PropertyDescriptor {
    PropertyDescriptor { name: format!("{MODULE_ID}.{name}"), kind, savable: false, summary: "A property.".into() }
}

#[test]
fn flow_reads_each_kind_as_written() {
    let host = TestHost::builder().module_id(MODULE_ID).load::<Keeper>().unwrap();
    host.activate().unwrap();
    let properties = [
        property("on", PropertyKind::Bool { default: true }),
        PropertyDescriptor { savable: true, ..property("count", PropertyKind::Int { default: 3, range: None }) },
        property("level", PropertyKind::Int { default: -2, range: Some(-5..=5) }),
        property("strength", PropertyKind::Double { default: 0.5, range: Some(0.0..=1.0) }),
        property("gain", PropertyKind::Double { default: 2.0, range: None }),
        property("label", PropertyKind::String { default: String::new() }),
        property("mode", PropertyKind::Choice { default: "best".into(), choices: vec!["fast".into(), "best".into()] }),
        property("limits", PropertyKind::Int { default: 0, range: Some(i64::MIN..=i64::MAX) }),
    ];
    for property in &properties {
        register(property.clone()).unwrap();
    }
    assert_eq!(host.properties(), properties);
    assert_eq!(host.property("mode"), Some(properties[6].clone()));
}

#[test]
fn registers_until_deactivated() {
    let host = TestHost::builder().module_id(MODULE_ID).load::<Keeper>().unwrap();
    host.activate().unwrap();
    let on = property("on", PropertyKind::Bool { default: false });
    register(on.clone()).unwrap();
    let duplicate = ModuleError::new(ErrorCode::DUPLICATE, "com.example.test.on is registered");
    assert_eq!(register(on.clone()), Err(duplicate));
    host.deactivate();
    assert!(host.properties().is_empty());
    assert_eq!(register(on), Err(ModuleError::new(ErrorCode::REVOKED, "the module is deactivated")));
}

#[test]
fn needs_flows_capability() {
    let capabilities: Vec<Capability> =
        Capability::ALL.iter().copied().filter(|capability| *capability != Capability::VOCABULARY_PROPERTY).collect();
    let host = TestHost::builder().module_id(MODULE_ID).capabilities(&capabilities).load::<Keeper>().unwrap();
    host.activate().unwrap();
    let refused = register(property("on", PropertyKind::Bool { default: false }));
    assert_eq!(refused, Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks vocabulary.property")));
    assert!(host.properties().is_empty());
}
