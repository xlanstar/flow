import FlowMedia

/// Facts from a ProRes frame header (SMPTE RDD 36 §5.1), which leads every packet.
enum ProResFrameHeader {
    /// `interlace_mode`: 1 top field first, 2 bottom field first, else progressive.
    static func fields(of packet: UnsafeRawBufferPointer) -> FrameFields {
        // frame_size, `icpf`, frame_header_size, version, creator, width, height, then the flags.
        guard packet.count > 20, packet[4] == 0x69, packet[5] == 0x63, packet[6] == 0x70, packet[7] == 0x66 else { return .progressive }
        return switch packet[20] >> 2 & 3 {
        case 1: FrameFields(order: .topFieldFirst)
        case 2: FrameFields(order: .bottomFieldFirst)
        default: .progressive
        }
    }
}
