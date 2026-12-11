//! Node types of the Frame Graph and their filter nodes as Flow registers, makes, and prepares them, through
//! `testing::TestHost`.

use flow_module_sdk::objc2::runtime::ProtocolObject;
use flow_module_sdk::objc2_metal::{MTL4ComputeCommandEncoder, MTLCreateSystemDefaultDevice, MTLDevice};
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

fn host(without: &[Capability]) -> TestHost {
    let capabilities: Vec<Capability> =
        Capability::ALL.iter().copied().filter(|capability| !without.contains(capability)).collect();
    let host = TestHost::builder().module_id(MODULE_ID).capabilities(&capabilities).load::<Keeper>().unwrap();
    host.activate().unwrap();
    host
}

/// A type of `graph` whose entries make what `node` makes.
struct Frames {
    graph: NodeGraph,
    node: fn() -> EntryNode,
}

impl NodeType for Frames {
    fn id(&self) -> &str {
        "com.example.test.frames"
    }

    fn title(&self) -> &str {
        "Frames"
    }

    fn graph(&self) -> NodeGraph {
        self.graph
    }

    fn parameters(&self) -> Vec<NodeParameter> {
        Vec::new()
    }

    fn make(&self, _arguments: &NodeArguments) -> Result<Vec<EntryNode>, ModuleError> {
        Ok(vec![(self.node)()])
    }
}

/// Halves the width, or with `changes_rate` the frame rate too.
struct Halving {
    changes_rate: bool,
}

impl FilterNode for Halving {
    fn id(&self) -> &str {
        "com.example.test.halving"
    }
}

impl Metal4FilterNode for Halving {
    fn pixel_formats(&self) -> Vec<VideoPixelFormat> {
        vec![VideoPixelFormat::NV12]
    }

    fn prepare(&self, input: &StreamSpec, _device: &ProtocolObject<dyn MTLDevice>) -> Result<StreamSpec, ModuleError> {
        let mut output = *input;
        output.size.width /= 2;
        if self.changes_rate {
            output.frame_rate = Some(Rational::new(50, 1));
        }
        Ok(output)
    }

    fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, _pass: Metal4FramePass<'_>) {}
}

fn halving() -> EntryNode {
    EntryNode::filter(Halving { changes_rate: false })
}

/// A Display Graph node.
struct Pass;

impl ShaderNode for Pass {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor::new("com.example.test.pass", Hook::Main)
    }

    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        Ok((*input).into())
    }
}

impl Metal4ShaderNode for Pass {
    fn prepare(&self, _device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        Ok(())
    }

    fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, _pass: Metal4NodePass<'_>) {}
}

#[test]
fn frame_types_need_frame_node() {
    let host = host(&[Capability::FRAME_NODE]);
    let refused = register(Frames { graph: NodeGraph::Frame, node: halving });
    assert_eq!(refused, Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks frame.node")));
    assert!(host.node_types().is_empty());
}

#[test]
fn filter_nodes_need_their_runtimes_capability() {
    let host = host(&[Capability::FRAME_NODE_METAL4]);
    register(Frames { graph: NodeGraph::Frame, node: halving }).unwrap();
    let node_type = host.node_type("frames").unwrap();
    assert_eq!(node_type.graph, NodeGraph::Frame);
    let made = node_type.make_filter_nodes(&NodeArguments::new()).map(|nodes| nodes.len());
    assert_eq!(made, Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks frame.node.metal4")));
}

/// Each graph takes only its nodes, with Flow's messages.
#[test]
fn nodes_of_the_other_graph_are_refused() {
    let host = host(&[]);
    register(Frames { graph: NodeGraph::Frame, node: || EntryNode::shader(Pass) }).unwrap();
    let frame = host.node_type("frames").unwrap();
    let made = frame.make_filter_nodes(&NodeArguments::new()).map(|nodes| nodes.len());
    assert_eq!(made, Err(ModuleError::failed("a Display Graph node for a node type of the Frame Graph")));
    let made = frame.make(&NodeArguments::new()).map(|nodes| nodes.len());
    assert_eq!(made, Err(ModuleError::failed("com.example.test.frames is of the Frame Graph: call make_filter_nodes")));
    drop(host);

    let host = self::host(&[]);
    register(Frames { graph: NodeGraph::Display, node: halving }).unwrap();
    let made = host.node_type("frames").unwrap().make(&NodeArguments::new()).map(|nodes| nodes.len());
    assert_eq!(made, Err(ModuleError::failed("a Frame Graph node for a node type of the Display Graph")));
}

/// `output` starts as the input: a node that changes only the size keeps the rest; the frame rate must stay.
#[test]
fn prepare_keeps_what_the_node_leaves() {
    let Some(device) = MTLCreateSystemDefaultDevice() else { return };
    let host = host(&[]);
    register(Frames { graph: NodeGraph::Frame, node: halving }).unwrap();
    let nodes = host.node_type("frames").unwrap().make_filter_nodes(&NodeArguments::new()).unwrap();
    assert_eq!(nodes.iter().map(|node| node.id.as_str()).collect::<Vec<_>>(), ["com.example.test.halving"]);
    assert_eq!(nodes[0].pixel_formats, [VideoPixelFormat::NV12]);
    let color = ColorInfo { primaries: 9, transfer: 16, matrix: 9, range: ColorRange::Full, chroma_location: Some(2) };
    let input = StreamSpec {
        size: PixelSize { width: 64, height: 32 },
        pixel_format: VideoPixelFormat::NV12,
        color,
        frame_rate: Some(Rational::new(24000, 1001)),
    };
    let expected = StreamSpec { size: PixelSize { width: 32, height: 32 }, ..input };
    assert_eq!(nodes[0].prepare(&input, &device), Ok(expected));
    drop((nodes, host));

    let host = self::host(&[]);
    register(Frames { graph: NodeGraph::Frame, node: || EntryNode::filter(Halving { changes_rate: true }) }).unwrap();
    let nodes = host.node_type("frames").unwrap().make_filter_nodes(&NodeArguments::new()).unwrap();
    let changed = ModuleError::failed("com.example.test.halving changes the frame rate");
    assert_eq!(nodes[0].prepare(&input, &device), Err(changed));
}
