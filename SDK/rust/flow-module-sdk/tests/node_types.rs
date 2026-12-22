//! Node types as Flow registers and makes them, through `testing::TestHost`.

use flow_module_sdk::objc2::runtime::ProtocolObject;
use flow_module_sdk::objc2_metal::{MTL4ComputeCommandEncoder, MTLDevice};
use flow_module_sdk::testing::TestHost;
use flow_module_sdk::*;
use std::cell::RefCell;
use std::sync::{Arc, Mutex};

const MODULE_ID: &str = "com.example.test";

thread_local! {
    /// The registry `Keeper` activated with.
    static REGISTRY: RefCell<Option<ComponentRegistry>> = const { RefCell::new(None) };
}

/// Registers nothing in `activate` and keeps its registry, for the tests to register through.
struct Keeper;

impl FlowModule for Keeper {
    fn new(_host: ModuleHost) -> Result<Self, ModuleError> {
        Ok(Self)
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        REGISTRY.set(Some(components.clone()));
        Ok(())
    }
}

fn register(node_type: impl NodeType) -> Result<(), ModuleError> {
    REGISTRY.with_borrow(|registry| registry.as_ref().expect("activated").register_node_type(node_type))
}

fn passes() -> NodeParameter {
    NodeParameter {
        name: "passes".into(),
        title: "Passes".into(),
        kind: NodeParameterKind::Number { range: 1.0..=3.0, integer: true },
        default: PropertyValue::Int(1),
    }
}

/// What a type's last `make` saw (whether it ran on the test's thread, and its arguments), its last `update` (the node
/// count and arguments), and its nodes' last `configure` (the context's arguments).
#[derive(Default)]
struct Seen {
    made: Option<(bool, NodeArguments)>,
    updated: Option<(usize, NodeArguments)>,
    configured: Option<NodeArguments>,
}

/// `passes` nodes; `update` keeps them while `passes` stays.
struct Passes {
    parameters: Vec<NodeParameter>,
    /// The test's thread, which `make` must not run on.
    thread: std::thread::ThreadId,
    seen: Arc<Mutex<Seen>>,
}

impl Passes {
    fn new(parameters: Vec<NodeParameter>) -> Self {
        Self { parameters, thread: std::thread::current().id(), seen: Arc::default() }
    }
}

impl NodeType for Passes {
    fn id(&self) -> &str {
        "com.example.test.passes"
    }

    fn title(&self) -> &str {
        "Passes"
    }

    fn parameters(&self) -> Vec<NodeParameter> {
        self.parameters.clone()
    }

    fn make(&self, arguments: &NodeArguments) -> Result<Vec<EntryNode>, ModuleError> {
        self.seen.lock().unwrap().made = Some((std::thread::current().id() == self.thread, arguments.clone()));
        let count = arguments.get("passes").and_then(PropertyValue::as_f64).unwrap_or(0.0) as usize;
        let samples = arguments.get("sample") == Some(&PropertyValue::Bool(true));
        let node = |_| if samples { EntryNode::sampler(Sample) } else { EntryNode::shader(Pass(self.seen.clone())) };
        Ok((0..count).map(node).collect())
    }

    fn update(&self, nodes: &[&dyn ShaderNode], arguments: &NodeArguments) -> bool {
        self.seen.lock().unwrap().updated = Some((nodes.len(), arguments.clone()));
        nodes.iter().all(|node| node.descriptor().id == "com.example.test.pass")
            && arguments.get("passes").and_then(PropertyValue::as_f64) == Some(nodes.len() as f64)
    }
}

struct Pass(Arc<Mutex<Seen>>);

impl ShaderNode for Pass {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor::new("com.example.test.pass", Hook::Main)
    }

    fn configure(&self, input: &NodeSpec, context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        self.0.lock().unwrap().configured = Some(context.arguments.clone());
        Ok((*input).into())
    }
}

impl Metal4ShaderNode for Pass {
    fn prepare(&self, _device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        Ok(())
    }

    fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, _pass: Metal4NodePass<'_>) {}
}

/// A sampler of the same id as `Pass`.
struct Sample;

impl ShaderNode for Sample {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor::new("com.example.test.pass", Hook::Scaled)
    }

    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        Ok((*input).into())
    }
}

impl Metal4SamplerNode for Sample {
    fn prepare(&self, _device: &ProtocolObject<dyn MTLDevice>) -> Result<Metal4SamplerFunction, ModuleError> {
        Err(ModuleError::failed("no function"))
    }
}

fn host(capabilities: &[Capability]) -> TestHost {
    let host = TestHost::builder().module_id(MODULE_ID).capabilities(capabilities).load::<Keeper>().unwrap();
    host.activate().unwrap();
    host
}

#[test]
fn flow_reads_each_kind_as_written() {
    let host = host(Capability::ALL);
    let parameters = vec![
        passes(),
        NodeParameter {
            name: "gain".into(),
            title: "Gain".into(),
            kind: NodeParameterKind::Number { range: -0.5..=2.5, integer: false },
            default: PropertyValue::Double(0.25),
        },
        NodeParameter {
            name: "on".into(),
            title: "On".into(),
            kind: NodeParameterKind::Bool,
            default: PropertyValue::Bool(true),
        },
        NodeParameter {
            name: "label".into(),
            title: "Label".into(),
            kind: NodeParameterKind::Choice(vec!["a".into(), "b".into()]),
            default: PropertyValue::String("a".into()),
        },
    ];
    register(Passes::new(parameters.clone())).unwrap();
    let node_type = host.node_type("passes").unwrap();
    assert_eq!(node_type.title, "Passes");
    assert_eq!(node_type.parameters, parameters);
    let duplicate = ModuleError::new(ErrorCode::DUPLICATE, "com.example.test.passes is registered");
    assert_eq!(register(Passes::new(Vec::new())), Err(duplicate));
}

/// Flow's checks and messages, which FlowExternalTests check of Flow.
#[test]
fn registration_refuses_what_flow_refuses() {
    let host = host(Capability::ALL);
    let parameter = |name: &str, kind, default| NodeParameter { name: name.into(), title: "X".into(), kind, default };
    let cases = [
        (vec![passes(), passes()], "Node type com.example.test.passes has parameters of the same name"),
        (
            vec![parameter("bypass", NodeParameterKind::Bool, PropertyValue::Bool(false))],
            "Node type com.example.test.passes has a parameter named type or bypass",
        ),
        (
            vec![parameter(
                "x",
                NodeParameterKind::Number { range: 0.0..=f64::INFINITY, integer: false },
                PropertyValue::Double(0.0),
            )],
            "parameter x: no minimum or maximum",
        ),
        (
            vec![parameter(
                "x",
                NodeParameterKind::Number { range: 0.0..=1e300, integer: true },
                PropertyValue::Int(0),
            )],
            "Range of com.example.test.passes.x is not finite or not within Int",
        ),
        (
            vec![parameter("x", NodeParameterKind::Choice(vec!["a".into()]), PropertyValue::String("b".into()))],
            "Default of com.example.test.passes.x does not normalize to itself",
        ),
    ];
    for (parameters, message) in cases {
        assert_eq!(register(Passes::new(parameters)), Err(ModuleError::failed(message)));
    }
    assert!(host.node_types().is_empty());
}

#[test]
fn needs_flows_capabilities() {
    let without = |missing: Capability| -> Vec<Capability> {
        Capability::ALL.iter().copied().filter(|capability| *capability != missing).collect()
    };
    let host = host(&without(Capability::NODE_TYPE));
    let refused = register(Passes::new(vec![passes()]));
    assert_eq!(refused, Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks node.type")));
    drop(host);
    let host = self::host(&without(Capability::DISPLAY_NODE_METAL4));
    register(Passes::new(vec![passes()])).unwrap();
    let made = host.node_type("passes").unwrap().make(&NodeArguments::new()).map(|nodes| nodes.len());
    assert_eq!(made, Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks display.node.metal4")));
}

/// An entry's samplers need `DISPLAY_SAMPLER_METAL4`; `update` gets them as it gets nodes.
#[test]
fn makes_and_updates_samplers() {
    let sample = NodeParameter {
        name: "sample".into(),
        title: "Sample".into(),
        kind: NodeParameterKind::Bool,
        default: PropertyValue::Bool(true),
    };
    let host = host(Capability::ALL);
    register(Passes::new(vec![passes(), sample.clone()])).unwrap();
    let node_type = host.node_type("passes").unwrap();
    let two = NodeArguments::from([("passes".into(), PropertyValue::Int(2))]);
    let nodes = node_type.make(&two).unwrap();
    assert_eq!(nodes.iter().map(|node| node.is_sampler).collect::<Vec<_>>(), [true, true]);
    assert!(node_type.update(&nodes, &two));
    drop((nodes, host));

    let without: Vec<Capability> = Capability::ALL
        .iter()
        .copied()
        .filter(|capability| *capability != Capability::DISPLAY_SAMPLER_METAL4)
        .collect();
    let host = self::host(&without);
    register(Passes::new(vec![passes(), sample])).unwrap();
    let made = host.node_type("passes").unwrap().make(&NodeArguments::new()).map(|nodes| nodes.len());
    assert_eq!(made, Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks display.sampler.metal4")));
}

/// `make` runs on another thread with normalized arguments, which its nodes' `configure` receives in the context;
/// `update` gets the nodes it made.
#[test]
fn makes_and_updates_as_flow() {
    let host = host(Capability::ALL);
    let passes_type = Passes::new(vec![passes()]);
    let seen = passes_type.seen.clone();
    register(passes_type).unwrap();
    let node_type = host.node_type("passes").unwrap();
    let nodes = node_type.make(&NodeArguments::from([("passes".into(), PropertyValue::Double(2.4))])).unwrap();
    let two = NodeArguments::from([("passes".into(), PropertyValue::Int(2))]);
    assert_eq!(seen.lock().unwrap().made, Some((false, two.clone())));
    assert_eq!(nodes.iter().map(|node| node.id.as_str()).collect::<Vec<_>>(), ["com.example.test.pass"; 2]);
    assert!(node_type.update(&nodes, &two));
    assert_eq!(seen.lock().unwrap().updated, Some((2, two.clone())));
    assert!(!node_type.update(&nodes, &NodeArguments::from([("passes".into(), PropertyValue::Int(3))])));

    let size = PixelSize { width: 4, height: 4 };
    let input = NodeSpec { size, pixel_format: TextureFormat::Rgba16Float, offset: [0.0; 2] };
    let context = NodeContext { arguments: two.clone(), ..NodeContext::new(Hook::Main, size, size) };
    nodes[0].configure(&input, &context).unwrap();
    assert_eq!(seen.lock().unwrap().configured, Some(two));
}
