use super::{Component, Components, ModuleLifetime, ModuleObject, Registration, Shared, checked, set_error};
use crate::abi::{AbiStruct, flow_str, slice, string};
use crate::error::{ErrorCode, ModuleError};
use crate::host::Capability;
use crate::media::PixelSize;
use crate::node::{NodeContext, NodeDescriptor, NodeSpec, NodeTextures, ScratchFormat, ScratchTexture};
use crate::node_type::{
    NodeArguments, NodeParameter, arguments_json, normalize, parameters_from_json, parameters_problem,
};
use flow_module_sdk_sys::*;
use objc2::runtime::ProtocolObject;
use objc2_metal::{MTLDevice, MTLResidencySet};
use std::any::Any;
use std::ffi::c_void;
use std::ptr;
use std::sync::{Arc, Mutex, PoisonError};

/// A `FlowDisplayNode` of runtime `metal4` the module registered, read as Flow reads it. Its `encode` is not run here;
/// `flow-module test` runs it on the GPU.
pub struct TestDisplayNode {
    pub id: String,
    /// What Flow read from the descriptor's JSON.
    pub descriptor: NodeDescriptor,
    node: Arc<ModuleObject<FlowDisplayNode>>,
    metal4: FlowMetal4Node,
    /// Both sides list `DISPLAY_NODE_STATE`.
    uses_state: bool,
}

// `metal4` is a copy of the module's function pointers, callable on the threads the ABI names.
unsafe impl Send for TestDisplayNode {}
unsafe impl Sync for TestDisplayNode {}

impl Component for TestDisplayNode {
    type VTable = FlowDisplayNode;
    const CAPABILITY: Capability = Capability::DISPLAY_NODE;

    fn id(&self) -> &str {
        &self.id
    }

    fn new(registration: Registration<Self::VTable>, shared: &Arc<Shared>) -> Result<Self, ModuleError> {
        let Registration { id, vtable, lifetime, .. } = registration;
        if let Some(refusal) = shared.refusal(Capability::DISPLAY_NODE_METAL4) {
            return Err(refusal);
        }
        let uses_state = shared.refusal(Capability::DISPLAY_NODE_STATE).is_none();
        Self::read(id, vtable, lifetime, uses_state, None)
    }

    fn list(components: &mut Components) -> &mut Vec<Arc<Self>> {
        &mut components.display_nodes
    }
}

impl TestDisplayNode {
    /// Room for scratch textures Flow gives `configure`.
    const SCRATCH_CAPACITY: usize = 32;

    /// Reads the descriptor and runtime interface, valid only during registration or `add_display_node`; `maker` is the
    /// type that made it, dropped after its `destroy`.
    fn read(
        id: String,
        vtable: FlowDisplayNode,
        lifetime: Arc<ModuleLifetime>,
        uses_state: bool,
        maker: Option<Arc<dyn Any + Send + Sync>>,
    ) -> Result<Self, ModuleError> {
        let runtime = unsafe { string(vtable.runtime) };
        if runtime != FLOW_RUNTIME_METAL4.to_str().unwrap_or_default() {
            return Err(ModuleError::new(ErrorCode::INCOMPATIBLE, format!("runtime {runtime} is unknown")));
        }
        let descriptor = NodeDescriptor::from_abi_json(&id, &unsafe { string(vtable.descriptor) })?;
        let interface = vtable.runtime_interface.cast::<FlowMetal4Node>();
        if interface.is_null() {
            return Err(ModuleError::failed("FlowDisplayNode.runtime_interface is missing"));
        }
        let metal4 = unsafe { FlowMetal4Node::read(interface) };
        let node = Arc::new(ModuleObject { vtable, lifetime, _maker: maker });
        Ok(Self { id, descriptor, node, metal4, uses_state })
    }

    /// As Flow does when the graph compiles. The module's `FlowNodeTextures.state` is in `state`; its `state_release`
    /// runs when that is dropped.
    pub fn configure(&self, input: &NodeSpec, context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        let vtable = &self.node.vtable;
        let configure = vtable.configure.expect("the SDK sets configure");
        let spec = input.flow();
        let json = context.abi_json();
        let mut output = FlowNodeSpec::empty();
        let mut scratch = vec![FlowScratchTexture::empty(); Self::SCRATCH_CAPACITY];
        let slots: Vec<*mut FlowScratchTexture> = scratch.iter_mut().map(ptr::from_mut).collect();
        let mut textures = FlowNodeTextures {
            output: &mut output,
            scratch: slots.as_ptr(),
            scratch_capacity: slots.len() as u32,
            ..FlowNodeTextures::empty()
        };
        checked(|error| unsafe { configure(vtable.ctx, &spec, flow_str(&json), &mut textures, error) })?;
        // Taken before anything can fail: Flow owns it once configure succeeds.
        let state = (self.uses_state && !textures.state.is_null()).then(|| {
            Arc::new(TestNodeState { state: textures.state, release: textures.state_release, node: self.node.clone() })
                as crate::node::NodeState
        });
        let scratch = unsafe { slice(textures.scratch, textures.scratch_count) }.iter().map(
            |texture| -> Result<_, ModuleError> {
                let texture = unsafe { FlowScratchTexture::read(*texture) };
                let format = ScratchFormat::from_raw(texture.format)
                    .ok_or_else(|| ModuleError::failed(format!("scratch format {}", texture.format)))?;
                Ok(ScratchTexture { size: PixelSize { width: texture.width, height: texture.height }, format })
            },
        );
        Ok(NodeTextures { output: NodeSpec::from_flow(output)?, scratch: scratch.collect::<Result<_, _>>()?, state })
    }

    pub fn set_quality(&self, level: u32) {
        let vtable = &self.node.vtable;
        if let Some(set) = vtable.set_quality {
            unsafe { set(vtable.ctx, i32::try_from(level).unwrap_or(i32::MAX)) };
        }
    }

    pub fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        let prepare = self.metal4.prepare.expect("the SDK sets prepare");
        let device = ptr::from_ref(device).cast_mut().cast();
        checked(|error| unsafe { prepare(self.node.vtable.ctx, device, error) })
    }

    /// The node's own resources, after `prepare`.
    pub fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        let set = self.metal4.residency_set.map(|set| unsafe { set(self.node.vtable.ctx) })?;
        unsafe { set.cast::<ProtocolObject<dyn MTLResidencySet>>().as_ref() }
    }
}

/// A FlowNodeTextures.state the module returned, as `NodeTextures::state`: as in Flow, its `state_release` runs once it
/// goes, before the node's `destroy`.
struct TestNodeState {
    state: *mut c_void,
    release: Option<unsafe extern "C" fn(*mut c_void, *mut c_void)>,
    /// Kept until the release, so the node's `destroy` comes after.
    node: Arc<ModuleObject<FlowDisplayNode>>,
}

// The module's state is passed only to its node's functions, on the threads the ABI names.
unsafe impl Send for TestNodeState {}
unsafe impl Sync for TestNodeState {}

impl Drop for TestNodeState {
    fn drop(&mut self) {
        if let Some(release) = self.release {
            unsafe { release(self.node.vtable.ctx, self.state) };
        }
    }
}

/// A `FlowNodeType` the module registered, read and checked as Flow reads it; its nodes are `TestDisplayNode`s.
pub struct TestNodeType {
    pub id: String,
    pub title: String,
    /// What Flow read from `parameters`' JSON.
    pub parameters: Vec<NodeParameter>,
    node_type: Arc<ModuleObject<FlowNodeType>>,
    /// What every node id starts with: the module's id and a dot.
    id_prefix: String,
    /// Why `DISPLAY_NODE` or `DISPLAY_NODE_METAL4` cannot be used, if either cannot.
    display_refusal: Option<ModuleError>,
    uses_state: bool,
}

impl Component for TestNodeType {
    type VTable = FlowNodeType;
    const CAPABILITY: Capability = Capability::NODE_TYPE;

    fn id(&self) -> &str {
        &self.id
    }

    /// Reads the title and parameters, valid only during registration.
    fn new(registration: Registration<Self::VTable>, shared: &Arc<Shared>) -> Result<Self, ModuleError> {
        let Registration { id, vtable, lifetime, .. } = registration;
        if shared.components().node_types.iter().any(|registered| registered.id == id) {
            return Err(ModuleError::new(ErrorCode::DUPLICATE, format!("{id} is registered")));
        }
        if vtable.make.is_none() {
            return Err(ModuleError::failed("FlowNodeType.make is missing"));
        }
        match vtable.graph {
            FLOW_NODE_GRAPH_DISPLAY => {}
            FLOW_NODE_GRAPH_FRAME => {
                return Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow lacks Frame Graph node types"));
            }
            graph => return Err(ModuleError::failed(format!("graph {graph}"))),
        }
        let title = unsafe { string(vtable.title) };
        if title.is_empty() {
            return Err(ModuleError::failed("no title"));
        }
        let parameters = parameters_from_json(&unsafe { string(vtable.parameters) })?;
        if let Some(problem) = parameters_problem(&parameters, &id) {
            return Err(ModuleError::failed(problem));
        }
        Ok(Self {
            id_prefix: format!("{}.", shared.module_id),
            display_refusal: shared
                .refusal(Capability::DISPLAY_NODE)
                .or_else(|| shared.refusal(Capability::DISPLAY_NODE_METAL4)),
            uses_state: shared.refusal(Capability::DISPLAY_NODE_STATE).is_none(),
            node_type: ModuleObject::new(vtable, lifetime),
            id,
            title,
            parameters,
        })
    }

    fn list(components: &mut Components) -> &mut Vec<Arc<Self>> {
        &mut components.node_types
    }
}

impl TestNodeType {
    /// `arguments` as Flow passes an entry's: each parameter's value normalized, or its default if missing or not of its
    /// kind.
    pub fn normalize(&self, arguments: &NodeArguments) -> NodeArguments {
        self.parameters
            .iter()
            .map(|parameter| {
                let value = arguments.get(&parameter.name).and_then(|value| normalize(parameter, value));
                (parameter.name.clone(), value.unwrap_or_else(|| parameter.default.clone()))
            })
            .collect()
    }

    /// Makes an entry's nodes as Flow does: with `arguments` normalized, on another thread, which this waits for.
    pub fn make(&self, arguments: &NodeArguments) -> Result<Vec<TestDisplayNode>, ModuleError> {
        let arguments = self.normalize(arguments);
        std::thread::scope(|scope| scope.spawn(|| self.make_here(&arguments)).join())
            .unwrap_or_else(|_| Err(ModuleError::failed("make panicked")))
    }

    /// As Flow asks when an entry's arguments change: whether `nodes`, which `make` returned for it, take `arguments`
    /// (normalized) instead of a new `make`.
    pub fn update(&self, nodes: &[TestDisplayNode], arguments: &NodeArguments) -> bool {
        let Some(update) = self.node_type.vtable.update else { return false };
        let contexts: Vec<*mut c_void> = nodes.iter().map(|node| node.node.vtable.ctx).collect();
        let json = arguments_json(&self.normalize(arguments));
        unsafe { update(self.node_type.vtable.ctx, contexts.as_ptr(), contexts.len() as u32, flow_str(&json)) != 0 }
    }

    fn make_here(&self, arguments: &NodeArguments) -> Result<Vec<TestDisplayNode>, ModuleError> {
        let sink = Sink { node_type: self, nodes: Mutex::new(Vec::new()) };
        let flow = FlowNodeSink {
            ctx: ptr::from_ref(&sink).cast_mut().cast(),
            add_display_node: Some(add_display_node),
            ..FlowNodeSink::empty()
        };
        let make = self.node_type.vtable.make.expect("checked at registration");
        let json = arguments_json(arguments);
        let made = checked(|error| unsafe { make(self.node_type.vtable.ctx, flow_str(&json), &flow, error) });
        let nodes = sink.nodes.into_inner().unwrap_or_else(PoisonError::into_inner);
        made.map(|()| nodes)
    }
}

/// The FlowNodeSink of one `make`.
struct Sink<'a> {
    node_type: &'a TestNodeType,
    nodes: Mutex<Vec<TestDisplayNode>>,
}

impl Sink<'_> {
    /// As Flow's sink: the node's capabilities and id, then what `register_display_node` checks.
    fn add(&self, id: String, node: *const FlowDisplayNode) -> Result<(), ModuleError> {
        if node.is_null() {
            return Err(ModuleError::failed("NULL argument"));
        }
        let size = unsafe { node.cast::<u32>().read() } as usize;
        if size <= 2 * size_of::<usize>() {
            return Err(ModuleError::failed(format!(
                "FlowDisplayNode.size is {size}; set it to sizeof(FlowDisplayNode)"
            )));
        }
        let node_type = self.node_type;
        if let Some(refusal) = &node_type.display_refusal {
            return Err(refusal.clone());
        }
        let prefix = &node_type.id_prefix;
        if !id.starts_with(prefix.as_str()) || id.len() == prefix.len() {
            return Err(ModuleError::failed(format!(
                "component id \"{id}\" must start with \"{prefix}\" (the manifest's id and a dot)"
            )));
        }
        let vtable = unsafe { FlowDisplayNode::read(node) };
        let maker: Arc<dyn Any + Send + Sync> = node_type.node_type.clone();
        let made =
            TestDisplayNode::read(id, vtable, node_type.node_type.lifetime.clone(), node_type.uses_state, Some(maker))?;
        self.nodes.lock().unwrap_or_else(PoisonError::into_inner).push(made);
        Ok(())
    }
}

unsafe extern "C" fn add_display_node(
    ctx: *mut c_void,
    id: FlowStr,
    node: *const FlowDisplayNode,
    error: *mut FlowError,
) -> i32 {
    let sink = unsafe { &*ctx.cast::<Sink<'_>>() };
    match sink.add(unsafe { string(id) }, node) {
        Ok(()) => FLOW_OK,
        Err(failure) => {
            set_error(error, &failure.message);
            failure.code.0
        }
    }
}
