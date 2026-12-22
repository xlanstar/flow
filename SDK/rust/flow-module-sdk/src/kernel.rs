use crate::error::ModuleError;
use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2_foundation::NSString;
use objc2_metal::{
    MTL4ArgumentTable, MTL4ArgumentTableDescriptor, MTL4ComputeCommandEncoder, MTLBuffer, MTLComputePipelineState,
    MTLDevice, MTLLibrary, MTLResidencySet, MTLSize, MTLTexture,
};
use std::sync::OnceLock;

/// One compute function of a `Metal4ShaderNode` or `Metal4FilterNode` with its pipeline state and argument table: made
/// by `prepare` and dispatched in `encode` without allocating.
///
/// ```no_run
/// # use flow_module_sdk::*;
/// # use flow_module_sdk::objc2::runtime::ProtocolObject;
/// # use flow_module_sdk::objc2_metal::*;
/// # struct InvertNode { host: ModuleHost, kernel: Metal4ComputeKernel }
/// # impl InvertNode {
/// // kernel: Metal4ComputeKernel::new("invert", 2, 0)
/// fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
///     self.kernel.prepare(device, || self.host.make_shader_library(device, None))
/// }
///
/// fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4NodePass<'_>) {
///     self.kernel.dispatch(encoder, pass.output, |table| {
///         table.set_texture(pass.input.texture, 0);
///         table.set_texture(pass.output, 1);
///     });
/// }
/// # }
/// ```
pub struct Metal4ComputeKernel {
    function: String,
    /// Bind counts of its argument table.
    textures: usize,
    buffers: usize,
    prepared: OnceLock<Prepared>,
}

/// What `prepare` made for one device.
struct Prepared {
    device: u64,
    state: Retained<ProtocolObject<dyn MTLComputePipelineState>>,
    table: Retained<ProtocolObject<dyn MTL4ArgumentTable>>,
    group: MTLSize,
}

// Immutable once made: the pipeline state is thread-safe, and only `dispatch`, on the Render thread, uses the table.
unsafe impl Send for Prepared {}
unsafe impl Sync for Prepared {}

impl Metal4ComputeKernel {
    /// `function` of the library `prepare` takes, with an argument table of `textures` textures and `buffers` buffers.
    pub fn new(function: impl Into<String>, textures: usize, buffers: usize) -> Self {
        Self { function: function.into(), textures, buffers, prepared: OnceLock::new() }
    }

    /// From `Metal4ShaderNode::prepare`, on any thread, possibly concurrently: makes the pipeline state from `library`
    /// once; again for the same device returns at once, without calling `library`. Fails for another device.
    pub fn prepare(
        &self,
        device: &ProtocolObject<dyn MTLDevice>,
        library: impl FnOnce() -> Result<Retained<ProtocolObject<dyn MTLLibrary>>, ModuleError>,
    ) -> Result<(), ModuleError> {
        if self.prepared.get().is_none() {
            let compute = library()?
                .newFunctionWithName(&NSString::from_str(&self.function))
                .ok_or_else(|| ModuleError::failed(format!("no function {} in the library", self.function)))?;
            let descriptor = MTL4ArgumentTableDescriptor::new();
            descriptor.setMaxTextureBindCount(self.textures);
            descriptor.setMaxBufferBindCount(self.buffers);
            let state = device.newComputePipelineStateWithFunction_error(&compute)?;
            let width = state.threadExecutionWidth();
            let group = MTLSize { width, height: (state.maxTotalThreadsPerThreadgroup() / width / 2).max(1), depth: 1 };
            let _ = self.prepared.set(Prepared {
                device: device.registryID(),
                state,
                table: device.newArgumentTableWithDescriptor_error(&descriptor)?,
                group,
            });
        }
        match self.prepared.get() {
            Some(prepared) if prepared.device == device.registryID() => Ok(()),
            _ => Err(ModuleError::failed(format!("{} was made for another device", self.function))),
        }
    }

    /// From `Metal4ShaderNode::encode`: lets `bind` fill the argument table, then dispatches one thread per pixel of
    /// `size`. Does nothing before `prepare`.
    pub fn dispatch(
        &self,
        encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>,
        size: &ProtocolObject<dyn MTLTexture>,
        bind: impl FnOnce(&Metal4KernelTable<'_>),
    ) {
        self.dispatch_threads(encoder, size.width(), size.height(), bind);
    }

    /// The same for `width` × `height` threads, e.g. for a part of a texture or one thread for several of its pixels.
    pub fn dispatch_threads(
        &self,
        encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>,
        width: usize,
        height: usize,
        bind: impl FnOnce(&Metal4KernelTable<'_>),
    ) {
        let Some(prepared) = self.prepared.get() else { return };
        bind(&Metal4KernelTable { table: &prepared.table, textures: self.textures, buffers: self.buffers });
        encoder.setComputePipelineState(&prepared.state);
        encoder.setArgumentTable(Some(&prepared.table));
        encoder.dispatchThreads_threadsPerThreadgroup(MTLSize { width, height, depth: 1 }, prepared.group);
    }
}

/// The argument table `Metal4ComputeKernel::dispatch` lends its `bind`: binds by index below the kernel's counts, which
/// objc2's unchecked methods leave to the caller.
pub struct Metal4KernelTable<'a> {
    table: &'a ProtocolObject<dyn MTL4ArgumentTable>,
    textures: usize,
    buffers: usize,
}

impl Metal4KernelTable<'_> {
    /// Panics at or past the kernel's `textures`.
    pub fn set_texture(&self, texture: &ProtocolObject<dyn MTLTexture>, index: usize) {
        assert!(index < self.textures, "texture index {index} of a table of {}", self.textures);
        unsafe { self.table.setTexture_atIndex(texture.gpuResourceID(), index) };
    }

    /// Binds the buffer at `address`, e.g. `Metal4NodePass::uniform_address`. Panics at or past the kernel's `buffers`.
    pub fn set_address(&self, address: u64, index: usize) {
        assert!(index < self.buffers, "buffer index {index} of a table of {}", self.buffers);
        unsafe { self.table.setAddress_atIndex(address, index) };
    }

    /// The table, for what the methods above do not bind.
    pub fn table(&self) -> &ProtocolObject<dyn MTL4ArgumentTable> {
        self.table
    }
}

/// A Metal object of a node's own, e.g. its residency set or a lookup texture: made once by `prepare`, then only read,
/// and `Send + Sync` as a node must be.
///
/// ```no_run
/// # use flow_module_sdk::*;
/// # use flow_module_sdk::objc2::runtime::ProtocolObject;
/// # use flow_module_sdk::objc2_metal::*;
/// # struct LutNode { residency: Metal4NodeObject<dyn MTLResidencySet> }
/// # impl LutNode {
/// // residency: Metal4NodeObject::new()
/// fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
///     self.residency.prepare(device, || Ok(device.newResidencySetWithDescriptor_error(&MTLResidencySetDescriptor::new())?))?;
///     Ok(())
/// }
///
/// fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
///     self.residency.get()
/// }
/// # }
/// ```
pub struct Metal4NodeObject<P: ?Sized + ThreadSafeMetal> {
    /// The device's `registryID` and the object.
    prepared: OnceLock<(u64, Retained<ProtocolObject<P>>)>,
}

// Metal lets any thread use the objects `ThreadSafeMetal` admits.
unsafe impl<P: ?Sized + ThreadSafeMetal> Send for Metal4NodeObject<P> {}
unsafe impl<P: ?Sized + ThreadSafeMetal> Sync for Metal4NodeObject<P> {}

impl<P: ?Sized + ThreadSafeMetal> Metal4NodeObject<P> {
    pub const fn new() -> Self {
        Self { prepared: OnceLock::new() }
    }

    /// From `Metal4ShaderNode::prepare`, on any thread, possibly concurrently: makes the object with `make` once; again
    /// for the same device returns it at once, without calling `make`. Fails for another device.
    pub fn prepare(
        &self,
        device: &ProtocolObject<dyn MTLDevice>,
        make: impl FnOnce() -> Result<Retained<ProtocolObject<P>>, ModuleError>,
    ) -> Result<&ProtocolObject<P>, ModuleError> {
        if self.prepared.get().is_none() {
            let _ = self.prepared.set((device.registryID(), make()?));
        }
        match self.prepared.get() {
            Some((registry_id, object)) if *registry_id == device.registryID() => Ok(object),
            _ => Err(ModuleError::failed("a Metal object of the node was made for another device")),
        }
    }

    /// The object, after `prepare`.
    pub fn get(&self) -> Option<&ProtocolObject<P>> {
        self.prepared.get().map(|(_, object)| &**object)
    }
}

impl<P: ?Sized + ThreadSafeMetal> Default for Metal4NodeObject<P> {
    fn default() -> Self {
        Self::new()
    }
}

/// The Metal protocols `Metal4NodeObject` holds: those whose objects any thread may use.
pub trait ThreadSafeMetal: sealed::Sealed {}

mod sealed {
    pub trait Sealed {}
}

macro_rules! thread_safe_metal {
    ($($protocol:ident),*) => {$(
        impl sealed::Sealed for dyn $protocol {}
        impl ThreadSafeMetal for dyn $protocol {}
    )*};
}

thread_safe_metal!(MTLBuffer, MTLLibrary, MTLResidencySet, MTLTexture);
