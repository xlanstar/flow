use super::{Component, Components, ModuleObject, Registration, Shared, checked};
use crate::abi::{AbiStruct, flow_str, slice, string};
use crate::error::{ErrorCode, ModuleError};
use crate::host::Capability;
use crate::media::PixelSize;
use crate::node::{NodeContext, NodeDescriptor, NodeSpec, NodeTextures, ScratchFormat, ScratchTexture};
use flow_module_sdk_sys::*;
use objc2::runtime::ProtocolObject;
use objc2_metal::{MTLDevice, MTLResidencySet};
use std::ffi::c_void;
use std::ptr;
use std::sync::Arc;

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

    /// Reads the descriptor and runtime interface, valid only during registration.
    fn new(registration: Registration<Self::VTable>, shared: &Arc<Shared>) -> Result<Self, ModuleError> {
        let Registration { id, vtable, lifetime, .. } = registration;
        let runtime = unsafe { string(vtable.runtime) };
        if runtime != FLOW_RUNTIME_METAL4.to_str().unwrap_or_default() {
            return Err(ModuleError::new(ErrorCode::INCOMPATIBLE, format!("runtime {runtime} is unknown")));
        }
        if let Some(refusal) = shared.refusal(Capability::DISPLAY_NODE_METAL4) {
            return Err(refusal);
        }
        let descriptor = NodeDescriptor::from_abi_json(&id, &unsafe { string(vtable.descriptor) })?;
        let interface = vtable.runtime_interface.cast::<FlowMetal4Node>();
        if interface.is_null() {
            return Err(ModuleError::failed("FlowDisplayNode.runtime_interface is missing"));
        }
        let metal4 = unsafe { FlowMetal4Node::read(interface) };
        let uses_state = shared.refusal(Capability::DISPLAY_NODE_STATE).is_none();
        Ok(Self { id, descriptor, node: ModuleObject::new(vtable, lifetime), metal4, uses_state })
    }

    fn list(components: &mut Components) -> &mut Vec<Arc<Self>> {
        &mut components.display_nodes
    }
}

impl TestDisplayNode {
    /// Room for scratch textures Flow gives `configure`.
    const SCRATCH_CAPACITY: usize = 32;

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
