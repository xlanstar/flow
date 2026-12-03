import FlowMedia
import libavcodec

extension CodecID {
    /// Every AVCodecID keeps its identity, so modules can decode codecs Flow has no constant for.
    init(_ id: AVCodecID) {
        self = id == AV_CODEC_ID_NONE || avcodec_descriptor_get(id) == nil
            ? .unknown : CodecID(String(cString: avcodec_get_name(id)))
    }

    var avCodecID: AVCodecID { avcodec_descriptor_get_by_name(rawValue)?.pointee.id ?? AV_CODEC_ID_NONE }
}
