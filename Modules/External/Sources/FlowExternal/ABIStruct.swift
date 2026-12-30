import Darwin
import FlowMedia
import FlowModuleABI

/// A `flow_module.h` struct that starts with `uint32_t size` and grows only at the end.
protocol ABIStruct {
    init()
    var size: UInt32 { get set }
}

extension ABIStruct {
    /// Its typedef name in `flow_module.h`, for messages: Swift names it after its tag, `<name>_r<N>`.
    static var typedefName: String {
        // Typedef names have no `_`; a Regex would link _StringProcessing.
        String(String(describing: Self.self).prefix { $0 != "_" })
    }

    /// Zeroed with `size` set to C's `sizeof`, for a struct Flow writes or the callee fills.
    static func empty() -> Self {
        var value = Self()
        value.size = UInt32(MemoryLayout<Self>.stride)
        return value
    }

    /// A struct the module wrote: only the fields within its `size`, the rest zero, so one built against an older header
    /// reads as it meant.
    init(reading pointer: UnsafePointer<Self>) {
        self.init()
        let size = min(Int(UnsafeRawPointer(pointer).load(as: UInt32.self)), MemoryLayout<Self>.size)
        withUnsafeMutableBytes(of: &self) { bytes in
            bytes.baseAddress?.copyMemory(from: pointer, byteCount: size)
        }
    }

    /// Fills a struct the module passed: only the fields within the `size` it set.
    func write(to pointer: UnsafeMutablePointer<Self>) {
        let size = min(Int(UnsafeRawPointer(pointer).load(as: UInt32.self)), MemoryLayout<Self>.size)
        guard size > MemoryLayout<UInt32>.size else { return }
        withUnsafeBytes(of: self) { bytes in
            let offset = MemoryLayout<UInt32>.size
            // swiftlint:disable:next force_unwrapping - A struct's bytes have an address.
            (UnsafeMutableRawPointer(pointer) + offset).copyMemory(from: bytes.baseAddress! + offset, byteCount: size - offset)
        }
    }
}

extension FlowError: ABIStruct {}
extension FlowHost: ABIStruct {}
extension FlowHDRMetadata: ABIStruct {}
extension FlowVideoFormat: ABIStruct {}
extension FlowAudioFormat: ABIStruct {}
extension FlowSubtitleFormat: ABIStruct {}
extension FlowTrack: ABIStruct {}
extension FlowAttachment: ABIStruct {}
extension FlowPacket: ABIStruct {}
extension FlowVideoFrame: ABIStruct {}
extension FlowMediaSource: ABIStruct {}
extension FlowMediaSourceFactory: ABIStruct {}
extension FlowMediaOpener: ABIStruct {}
extension FlowDemuxer: ABIStruct {}
extension FlowDemuxerFactory: ABIStruct {}
extension FlowFrameSink: ABIStruct {}
extension FlowVideoDecoder: ABIStruct {}
extension FlowVideoDecoderConfiguration: ABIStruct {}
extension FlowVideoDecoderFactory: ABIStruct {}
extension FlowPCMFormat: ABIStruct {}
extension FlowPCMSink: ABIStruct {}
extension FlowAudioDecoder: ABIStruct {}
extension FlowAudioDecoderConfiguration: ABIStruct {}
extension FlowAudioDecoderFactory: ABIStruct {}
extension FlowASSEvent: ABIStruct {}
extension FlowBitmapRect: ABIStruct {}
extension FlowBitmapEvent: ABIStruct {}
extension FlowSubtitleEventSink: ABIStruct {}
extension FlowSubtitleDecoder: ABIStruct {}
extension FlowSubtitleDecoderFactory: ABIStruct {}
extension FlowNodeSpec: ABIStruct {}
extension FlowScratchTexture: ABIStruct {}
extension FlowNodeTextures: ABIStruct {}
extension FlowDisplayNode: ABIStruct {}
extension FlowMetal4NodeTexture: ABIStruct {}
extension FlowMetal4NodePass: ABIStruct {}
extension FlowMetal4Node: ABIStruct {}
extension FlowMetal4SamplerFunction: ABIStruct {}
extension FlowMetal4Sampler: ABIStruct {}
extension FlowStreamSpec: ABIStruct {}
extension FlowFrameNode: ABIStruct {}
extension FlowMetal4WindowFrame: ABIStruct {}
extension FlowMetal4FramePass: ABIStruct {}
extension FlowMetal4FilterNode: ABIStruct {}
extension FlowNodeSink: ABIStruct {}
extension FlowNodeType: ABIStruct {}
extension FlowComponentInfo: ABIStruct {}
extension FlowComponentRegistry: ABIStruct {}
extension FlowModuleABI.FlowModule: ABIStruct {}

extension FlowStr {
    /// The text, invalid UTF-8 repaired; empty for none.
    var string: String {
        guard let data, length > 0 else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: data, count: Int(clamping: length)), as: UTF8.self)
    }

    /// `nil` for empty.
    var optionalString: String? {
        length > 0 ? string : nil
    }
}

extension FlowTime {
    static let none = FlowTime(value: 0, timescale: 0)

    init(_ time: MediaTime?) {
        self = time.map { FlowTime(value: $0.value, timescale: $0.timescale) } ?? .none
    }

    /// `nil` for none, including a negative timescale.
    var mediaTime: MediaTime? {
        timescale > 0 ? MediaTime(value: value, timescale: timescale) : nil
    }
}

/// Runs a module function that takes a `FlowError`; returns its result and the message it set, freed.
@inline(__always)
func withModuleError(_ body: (UnsafeMutablePointer<FlowError>) -> Int32) -> (code: Int32, message: String) {
    var error = FlowError.empty()
    let code = body(&error)
    return (code, error.message.data == nil ? "" : NativeHost.takeMessage(&error))
}

/// Text copied for the length of a call to the module.
func withFlowStr<Result>(_ text: String, _ body: (FlowStr) throws -> Result) rethrows -> Result {
    var text = text
    return try text.withUTF8 { bytes in
        try bytes.withMemoryRebound(to: CChar.self) { try body(FlowStr(data: $0.baseAddress, length: UInt64($0.count))) }
    }
}
