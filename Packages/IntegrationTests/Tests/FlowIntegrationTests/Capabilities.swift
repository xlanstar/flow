import AVFoundation
import FlowTestSupport
import IOKit
import Metal
import Synchronization
import Testing
import VideoToolbox

/// VideoToolbox reports VP9 only once its supplemental decoder is registered, as `FlowVideoToolbox` does.
private let hardwareVP9 = {
    VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
    return VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9)
}()

/// A virtual machine's VideoToolbox decodes through this driver.
private let paravirtualVideoDecoder = {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleVideoToolboxParavirtualizationDriver"))
    guard service != IO_OBJECT_NULL else { return false }
    IOObjectRelease(service)
    return true
}()

/// Cached: the device is looked up once per process.
private let hasMetal4 = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true

/// Whether VideoToolbox makes a session for each fixture's video, by name.
private let sessionsMade = Mutex<[String: Bool]>([:])

/// Whether VideoToolbox makes a session for `fixture`'s video, on the hardware decoder if it reports one for the codec,
/// as `FlowVideoToolbox` does.
private func videoToolboxMakesSession(for fixture: String) async -> Bool {
    if let made = sessionsMade.withLock({ $0[fixture] }) { return made }
    var made = false
    if let asset = try? AVURLAsset(url: Fixtures.url(fixture)),
       let track = try? await asset.loadTracks(withMediaType: .video).first,
       let description = try? await track.load(.formatDescriptions).first {
        let codec = CMFormatDescriptionGetMediaSubType(description)
        let specification = VTIsHardwareDecodeSupported(codec)
            ? [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary : nil
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: description, decoderSpecification: specification, imageBufferAttributes: nil,
            outputCallback: nil, decompressionSessionOut: &session
        )
        if let session { VTDecompressionSessionInvalidate(session) }
        made = status == noErr
    }
    sessionsMade.withLock { $0[fixture] = made }
    return made
}

extension Trait where Self == ConditionTrait {
    /// Skips without a Metal 4 GPU, as on a virtual machine's paravirtual GPU.
    static var requiresMetal4: Self { .enabled(if: hasMetal4, "Requires a Metal 4 GPU") }

    /// Skips without a VP9 hardware decoder, or with a paravirtual one: while it decodes, other sessions fail, in any
    /// process.
    static var requiresHardwareVP9: Self {
        .enabled(if: hardwareVP9 && !paravirtualVideoDecoder, "Requires a VP9 hardware decoder that is not paravirtual")
    }

    /// Skips without an AV1 hardware decoder (before the M3), or with a paravirtual one, as `requiresHardwareVP9`.
    static var requiresHardwareAV1: Self {
        .enabled(if: VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) && !paravirtualVideoDecoder, "Requires an AV1 hardware decoder that is not paravirtual")
    }

    /// Skips where VideoToolbox makes a hardware session for interlaced H.264, which the M4 Max's does not.
    static var lacksHardwareInterlacedH264: Self {
        .enabled("Requires a hardware decoder that takes no interlaced H.264") { await !videoToolboxMakesSession(for: "h264-1080i-tff.mp4") }
    }

    /// Skips unless VideoToolbox makes a session for each fixture's video, as a virtual machine's does not for ProRes
    /// 422 HQ and 4444.
    static func requiresVideoToolboxDecoder(for fixtures: String...) -> Self {
        .enabled("Requires a VideoToolbox decoder for \(fixtures.joined(separator: ", "))") {
            for fixture in fixtures where await !videoToolboxMakesSession(for: fixture) {
                return false
            }
            return true
        }
    }
}
