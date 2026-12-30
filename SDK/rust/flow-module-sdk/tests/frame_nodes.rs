//! Node types of the Frame Graph and their filter nodes as Flow registers, makes, and prepares them, through
//! `testing::TestHost`.

use flow_module_sdk::objc2::runtime::ProtocolObject;
use flow_module_sdk::objc2_metal::{MTL4ComputeCommandEncoder, MTLCreateSystemDefaultDevice, MTLDevice};
use flow_module_sdk::testing::{TestFilterNode, TestHost};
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

/// Reads `window` and outputs at `rate`.
#[derive(Default)]
struct Windowed {
    window: FrameWindow,
    passes_input_frames: bool,
    rate: Option<Rational>,
}

impl FilterNode for Windowed {
    fn id(&self) -> &str {
        "com.example.test.windowed"
    }
}

impl Metal4FilterNode for Windowed {
    fn pixel_formats(&self) -> Vec<VideoPixelFormat> {
        vec![VideoPixelFormat::NV12]
    }

    fn window(&self) -> FrameWindow {
        self.window
    }

    fn passes_input_frames(&self) -> bool {
        self.passes_input_frames
    }

    fn prepare(&self, input: &StreamSpec, _device: &ProtocolObject<dyn MTLDevice>) -> Result<StreamSpec, ModuleError> {
        Ok(StreamSpec { frame_rate: self.rate.or(input.frame_rate), ..*input })
    }

    fn encode(&self, _encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, _pass: Metal4FramePass<'_>) {}
}

/// Makes `node` as an entry of `host`, on which `Keeper` is activated.
fn make(host: &TestHost, node: fn() -> EntryNode) -> Result<TestFilterNode, ModuleError> {
    register(Frames { graph: NodeGraph::Frame, node })?;
    let mut nodes = host.node_type("frames").expect("registered").make_filter_nodes(&NodeArguments::new())?;
    Ok(nodes.remove(0))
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
    let changed =
        ModuleError::failed("com.example.test.halving raises the frame rate but does not read the next frame");
    assert_eq!(nodes[0].prepare(&input, &device), Err(changed));
}

#[test]
fn flow_reads_the_window() {
    let interpolator = make(&host(&[]), || {
        EntryNode::filter(Windowed { window: FrameWindow::new(1, 4), passes_input_frames: true, rate: None })
    })
    .unwrap();
    assert_eq!((interpolator.window, interpolator.passes_input_frames), (FrameWindow::new(1, 4), true));
    let single = make(&host(&[]), || EntryNode::filter(Windowed::default())).unwrap();
    assert_eq!((single.window, single.passes_input_frames), (FrameWindow::SINGLE, false));
}

/// The SDK refuses in `make`, as an older Flow would ignore the window; a node without one works there.
#[test]
fn windows_need_their_capability() {
    let nodes: [fn() -> EntryNode; 3] = [
        || EntryNode::filter(Windowed { window: FrameWindow::new(0, 1), ..Default::default() }),
        || EntryNode::filter(Windowed { window: FrameWindow::new(1, 0), ..Default::default() }),
        || EntryNode::filter(Windowed { passes_input_frames: true, ..Default::default() }),
    ];
    for node in nodes {
        let refused = make(&host(&[Capability::FRAME_NODE_WINDOW]), node).err();
        assert_eq!(refused, Some(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks frame.node.window")));
    }
    make(&host(&[Capability::FRAME_NODE_WINDOW]), || EntryNode::filter(Windowed::default())).unwrap();
}

#[test]
fn windows_have_a_limit() {
    let refused =
        make(&host(&[]), || EntryNode::filter(Windowed { window: FrameWindow::new(5, 0), ..Default::default() })).err();
    let problem = "com.example.test.windowed reads more than 4 frames before or after";
    assert_eq!(refused, Some(ModuleError::failed(problem)));
}

/// Only a node that reads the next frame raises a frame rate, only a known one, and never lowers it.
#[test]
fn prepare_raises_the_frame_rate() {
    let Some(device) = MTLCreateSystemDefaultDevice() else { return };
    let rate = Rational::new(24000, 1001);
    let input = StreamSpec {
        size: PixelSize { width: 64, height: 32 },
        pixel_format: VideoPixelFormat::NV12,
        color: ColorInfo::default(),
        frame_rate: Some(rate),
    };
    let interpolator = || {
        EntryNode::filter(Windowed {
            window: FrameWindow::new(0, 1),
            rate: Some(Rational::new(60000, 1001)),
            ..Default::default()
        })
    };
    let node = make(&host(&[]), interpolator).unwrap();
    let raised = StreamSpec { frame_rate: Some(Rational::new(60000, 1001)), ..input };
    assert_eq!(node.prepare(&input, &device), Ok(raised));
    for (frame_rate, problem) in [
        (None, "com.example.test.windowed changes the frame rate from or to an unknown one"),
        (Some(Rational::new(120, 1)), "com.example.test.windowed lowers the frame rate"),
    ] {
        assert_eq!(node.prepare(&StreamSpec { frame_rate, ..input }, &device), Err(ModuleError::failed(problem)));
    }
    let behind = || {
        EntryNode::filter(Windowed {
            window: FrameWindow::new(1, 0),
            rate: Some(Rational::new(60, 1)),
            ..Default::default()
        })
    };
    let changes =
        ModuleError::failed("com.example.test.windowed raises the frame rate but does not read the next frame");
    assert_eq!(make(&host(&[]), behind).unwrap().prepare(&input, &device), Err(changes));
}
