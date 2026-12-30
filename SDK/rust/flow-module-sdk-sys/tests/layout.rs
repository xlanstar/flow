//! The bindings' layout against layout.json, the copy of SDK/abi/layout.json: every struct of flow_module.h with its
//! size, alignment, and fields in order. FlowFrameInfo is the Shader ABI's, not in the bindings.

use flow_module_sdk_sys::*;
use serde_json::Value;
use std::mem::{align_of, offset_of, size_of};

/// Each struct's name, size, alignment, and fields with their offsets.
type Layout = (&'static str, usize, usize, Vec<(&'static str, usize)>);

macro_rules! layouts {
    ($($name:ident { $($field:ident),* $(,)? })*) => {
        vec![$((stringify!($name), size_of::<$name>(), align_of::<$name>(), vec![$((stringify!($field), offset_of!($name, $field))),*])),*]
    };
}

fn bindings() -> Vec<Layout> {
    layouts! {
    FlowStr { data, length }
    FlowTime { value, timescale }
    FlowError { size, message }
    FlowHost { size, ctx, capabilities, capability_count, log, error_set, ref_make, ref_retain, ref_release, error_clear, storage_directory, resources_directory, module_id }
    FlowHDRMetadata { size, max_cll, max_fall, display_primaries, display_luminance_min, display_luminance_max }
    FlowVideoFormat { size, codec_tag, codec, profile, level, bit_depth, chroma_bit_depth, width, height, rotation, pixel_aspect_numerator, pixel_aspect_denominator, frame_rate_numerator, frame_rate_denominator, reorder_depth, chroma_format, chroma_log2_horizontal, chroma_log2_vertical, color_primaries, color_transfer, color_matrix, color_range, chroma_location, mirrored, hdr, extradata, extradata_size }
    FlowAudioFormat { size, codec_tag, codec, sample_rate, channel_count, channel_mask, block_align, extradata, extradata_size }
    FlowSubtitleFormat { size, codec_tag, codec, width, height, extradata, extradata_size }
    FlowTrack { size, index, kind, is_default, video, audio, subtitle, duration, language, title }
    FlowAttachment { size, name, mime_type, data, data_size }
    FlowPacket { size, track_index, pts, dts, duration, bytes, byte_count, owner, trim_start, trim_end, padding, generation, is_keyframe, is_discardable }
    FlowVideoFrame { size, generation, pixel_buffer, pts, duration, rotation, pixel_aspect_numerator, pixel_aspect_denominator, color_primaries, color_transfer, color_matrix, color_range, chroma_location, mirrored }
    FlowMediaSource { size, ctx, url, is_seekable, length, read, cancel, destroy }
    FlowMediaSourceFactory { size, ctx, open, destroy }
    FlowMediaOpener { size, ctx, open }
    FlowDemuxer { size, ctx, track_count, track, attachment_count, attachment, set_enabled_tracks, read_packet, seek, cancel, destroy }
    FlowDemuxerFactory { size, ctx, probe, make, destroy }
    FlowFrameSink { size, ctx, push, frames_in_flight_did_decrease }
    FlowVideoDecoder { size, ctx, output_format, output_is_native, frames_in_flight, output_delay, decode, drain, flush, destroy }
    FlowVideoDecoderConfiguration { size, format, accepting, accepting_count, held_frames, background }
    FlowVideoDecoderFactory { size, ctx, support, make, destroy }
    FlowPCMFormat { size, sample_rate, channel_count, passthrough }
    FlowPCMSink { size, ctx, write }
    FlowAudioDecoder { size, ctx, decode, drain, flush, destroy }
    FlowAudioDecoderConfiguration { size, format, output }
    FlowAudioDecoderFactory { size, ctx, support, make, passthrough_format, destroy }
    FlowASSEvent { size, pts, duration, line }
    FlowBitmapRect { size, x, y, width, height, stride, pixels }
    FlowBitmapEvent { size, pts, duration, canvas_width, canvas_height, rects, rect_count }
    FlowSubtitleEventSink { size, ctx, add_ass, add_bitmap }
    FlowSubtitleDecoder { size, ctx, kind, ass_header, decode, flush, destroy }
    FlowSubtitleDecoderFactory { size, ctx, support, make, destroy }
    FlowNodeSpec { size, width, height, pixel_format, offset_x, offset_y }
    FlowScratchTexture { size, width, height, format }
    FlowNodeTextures { size, output, scratch, scratch_capacity, scratch_count, state, state_release }
    FlowDisplayNode { size, ctx, runtime, descriptor, configure, set_quality, runtime_interface, destroy }
    FlowMetal4NodeTexture { size, texture, offset_x, offset_y, multiplier }
    FlowMetal4NodePass { size, input, input_offset_x, input_offset_y, input_multiplier, bindings, binding_count, output, uniforms, uniform_address, uniform_length, headroom, frame_info, frame_info_length, scratch, scratch_count, state }
    FlowMetal4Node { size, prepare, encode, residency_set }
    FlowMetal4SamplerFunction { size, library, name, constants }
    FlowMetal4Sampler { size, prepare, encode, residency_set }
    FlowStreamSpec { size, width, height, pixel_format, frame_rate_numerator, frame_rate_denominator, color_primaries, color_transfer, color_matrix, color_range, chroma_location }
    FlowFrameNode { size, ctx, runtime, runtime_interface, destroy }
    FlowMetal4WindowFrame { size, plane_count, planes, index }
    FlowMetal4FramePass { size, input, input_count, output, output_count, window, window_count, position }
    FlowMetal4FilterNode { size, pixel_formats, pixel_format_count, prepare, encode, residency_set, frames_before, frames_after, passes_input_frames }
    FlowNodeSink { size, ctx, add_display_node, add_frame_node }
    FlowNodeType { size, ctx, title, graph, parameters, make, update, destroy }
    FlowComponentInfo { size, id, schemes, scheme_count }
    FlowComponentRegistry { size, ctx, register_media_source, register_demuxer, register_video_decoder, register_audio_decoder, register_subtitle_decoder, register_display_node, register_property, register_node_type }
    FlowModule { size, ctx, uses, use_count, activate, deactivate, destroy }
    }
}

#[test]
fn layout_matches_the_snapshot() {
    let snapshot: Value = serde_json::from_str(include_str!("layout.json")).expect("layout.json");
    assert_eq!(snapshot["abi_major"].as_u64(), Some(u64::from(FLOW_MODULE_ABI_MAJOR)));
    let structs = snapshot["structs"].as_object().expect("structs");
    let bindings = bindings();
    let mut names: Vec<&str> = structs.keys().map(String::as_str).filter(|name| *name != "FlowFrameInfo").collect();
    let mut bound: Vec<&str> = bindings.iter().map(|layout| layout.0).collect();
    names.sort_unstable();
    bound.sort_unstable();
    assert_eq!(bound, names, "structs");
    for (name, size, alignment, fields) in bindings {
        let expected = &structs[name];
        assert_eq!(Some(size as u64), expected["size"].as_u64(), "size of {name}");
        assert_eq!(Some(alignment as u64), expected["alignment"].as_u64(), "alignment of {name}");
        let snapshot: Vec<(&str, u64)> = expected["fields"]
            .as_array()
            .expect("fields")
            .iter()
            .map(|field| (field["name"].as_str().expect("name"), field["offset"].as_u64().expect("offset")))
            .collect();
        let bound: Vec<(&str, u64)> = fields.into_iter().map(|(field, offset)| (field, offset as u64)).collect();
        assert_eq!(bound, snapshot, "fields of {name}");
    }
}
