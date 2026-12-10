use crate::abi::AbiStruct;
use crate::host::{HostReference, ModuleHost, SharedBytes};
use crate::media::MediaTime;
use flow_module_sdk_sys::*;
use std::ptr;

/// Audio sample frames of a packet's decoded output that are not played, at the decoded sample rate.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct SampleTrim {
    /// Dropped from the start (encoder delay).
    pub start: i32,
    /// Dropped from the end (padding).
    pub end: i32,
}

/// A compressed access unit. A demuxer makes it with `new`; a decoder gets one borrowed for the call.
pub struct Packet {
    pub track_index: i32,
    pub pts: Option<MediaTime>,
    pub dts: Option<MediaTime>,
    pub duration: Option<MediaTime>,
    pub is_keyframe: bool,
    /// Decode for reference only and drop the output.
    pub is_discardable: bool,
    /// Audio sample frames to drop from the decoded output.
    pub trim: SampleTrim,
    /// Seek generation, set by Flow; decoders copy it to their frames.
    pub generation: u32,
    start: *const u8,
    length: usize,
    padding: usize,
    owner: Owner,
}

/// What keeps a packet's bytes.
enum Owner {
    None,
    /// A demuxer's: the count passes to Flow.
    Counted(HostReference),
    /// Flow's, for the length of a decoder's call.
    Borrowed(ModuleHost, *mut FlowRef),
}

// The bytes are immutable, kept by the owner, which Flow counts on any thread.
unsafe impl Send for Packet {}
unsafe impl Sync for Packet {}

impl Packet {
    /// A packet of `data` but its last `padding` bytes, which are zero and readable after the packet's bytes (FFmpeg's
    /// parsers read past the end); `data`'s owner passes to Flow with the packet. Not a keyframe, with no times.
    ///
    /// Panics if `padding` is longer than `data`.
    pub fn new(track_index: i32, data: SharedBytes, padding: usize) -> Self {
        assert!(padding <= data.len(), "the padding is longer than the data");
        let (owner, start, length) = data.into_parts();
        Self {
            track_index,
            pts: None,
            dts: None,
            duration: None,
            is_keyframe: false,
            is_discardable: false,
            trim: SampleTrim::default(),
            generation: 0,
            start,
            length: length - padding,
            padding,
            owner: Owner::Counted(owner),
        }
    }

    pub fn bytes(&self) -> &[u8] {
        if self.length == 0 { &[] } else { unsafe { std::slice::from_raw_parts(self.start, self.length) } }
    }

    /// Zeroed bytes readable after `bytes`.
    pub fn padding(&self) -> usize {
        self.padding
    }

    /// `bytes` kept past the call, by a count of the packet's owner; `None` for a packet without one.
    pub fn retain_bytes(&self) -> Option<SharedBytes> {
        let owner = match &self.owner {
            Owner::None => return None,
            Owner::Counted(owner) => owner.clone(),
            Owner::Borrowed(host, raw) => unsafe { HostReference::retaining(*host, *raw) }?,
        };
        Some(unsafe { SharedBytes::new(owner, self.start, self.length) })
    }

    /// A packet Flow passed a decoder, valid during the call.
    ///
    /// # Safety
    /// `packet` and its bytes are valid while the result lives.
    pub(crate) unsafe fn borrowing(packet: *const FlowPacket, host: ModuleHost) -> Self {
        let flow = unsafe { FlowPacket::read(packet) };
        let has_bytes = !flow.bytes.is_null() && flow.byte_count > 0;
        Self {
            track_index: flow.track_index,
            pts: MediaTime::from_flow(flow.pts),
            dts: MediaTime::from_flow(flow.dts),
            duration: MediaTime::from_flow(flow.duration),
            is_keyframe: flow.is_keyframe != 0,
            is_discardable: flow.is_discardable != 0,
            trim: SampleTrim { start: flow.trim_start.max(0), end: flow.trim_end.max(0) },
            generation: flow.generation,
            start: flow.bytes,
            length: if has_bytes { flow.byte_count as usize } else { 0 },
            padding: flow.padding.max(0) as usize,
            owner: if flow.owner.is_null() { Owner::None } else { Owner::Borrowed(host, flow.owner) },
        }
    }

    /// The FlowPacket a demuxer passes; the owner's count passes with it.
    pub(crate) fn into_flow(self) -> FlowPacket {
        let flow = self.flow(ptr::null_mut());
        let owner = match self.owner {
            Owner::Counted(owner) => owner.into_raw(),
            Owner::None | Owner::Borrowed(..) => ptr::null_mut(),
        };
        FlowPacket { owner, ..flow }
    }

    /// The FlowPacket Flow passes a decoder, its owner borrowed.
    #[cfg(feature = "testing")]
    pub(crate) fn borrowed_flow(&self) -> FlowPacket {
        self.flow(match &self.owner {
            Owner::None => ptr::null_mut(),
            Owner::Counted(owner) => owner.as_raw(),
            Owner::Borrowed(_, raw) => *raw,
        })
    }

    /// A packet a demuxer passed, taking the owner's count it passed.
    ///
    /// # Safety
    /// `flow`'s owner is a reference of `host`, or NULL; its bytes stay valid while the owner is counted.
    #[cfg(feature = "testing")]
    pub(crate) unsafe fn taking(flow: FlowPacket, host: ModuleHost) -> Self {
        let owner = flow.owner;
        let mut packet = unsafe { Self::borrowing(&flow, host) };
        packet.owner = match unsafe { HostReference::adopting(host, owner) } {
            Some(owner) => Owner::Counted(owner),
            None => Owner::None,
        };
        packet
    }

    fn flow(&self, owner: *mut FlowRef) -> FlowPacket {
        FlowPacket {
            track_index: self.track_index,
            pts: MediaTime::flow(self.pts),
            dts: MediaTime::flow(self.dts),
            duration: MediaTime::flow(self.duration),
            bytes: if self.length == 0 { ptr::null() } else { self.start },
            byte_count: self.length as u64,
            owner,
            trim_start: self.trim.start,
            trim_end: self.trim.end,
            padding: i32::try_from(self.padding).unwrap_or(i32::MAX),
            generation: self.generation,
            is_keyframe: u8::from(self.is_keyframe),
            is_discardable: u8::from(self.is_discardable),
            ..FlowPacket::empty()
        }
    }
}
