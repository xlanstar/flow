/// How the drawable is encoded and shown (docs/architecture/rendering.md#output-color).
// Encodable only, for MCP, like `PlayerTrack`.
public struct OutputColor: Sendable, Equatable, Encodable {
    public var primaries: ColorPrimaries
    public var transfer: TransferCharacteristics
    public var dynamicRange: DynamicRange
    public var toneMapping: ToneMapping

    public init(
        primaries: ColorPrimaries,
        transfer: TransferCharacteristics,
        dynamicRange: DynamicRange = .standard,
        toneMapping: ToneMapping = .none
    ) {
        self.primaries = primaries
        self.transfer = transfer
        self.dynamicRange = dynamicRange
        self.toneMapping = toneMapping
    }

    /// Whether `toneMapping` fits the signal: the compositor maps only PQ or HLG, and HLG carries no static metadata
    /// (docs/architecture/rendering.md#output-color).
    public var isValid: Bool {
        switch toneMapping {
        case .none: true
        case .compositor(let metadata): transfer.isHDR && (transfer != .aribStdB67 || metadata.isEmpty)
        }
    }
}

/// Brightness range the drawable is shown in; HDR with `.standard` still goes out as PQ or HLG, tone mapped to SDR white.
public enum DynamicRange: String, Sendable, Hashable, Encodable {
    /// Up to SDR white.
    case standard
    /// EDR, up to the display's headroom.
    case extended
}

/// Who fits the drawable's signal to the display's current range; exactly one side does.
public enum ToneMapping: Sendable, Equatable {
    /// The signal is already within range; the compositor must not map it.
    case none
    /// The compositor maps the signal to the current headroom by `metadata`, which describes the drawable, not the
    /// source; empty for HLG and where nothing is known.
    case compositor(HDRMetadata)
}

// Flat `toneMapping` name plus `metadata`: statistics and plan snapshots keep one shape for every case.
extension OutputColor {
    private enum CodingKeys: String, CodingKey {
        case primaries, transfer, dynamicRange, toneMapping, metadata
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(primaries, forKey: .primaries)
        try container.encode(transfer, forKey: .transfer)
        try container.encode(dynamicRange, forKey: .dynamicRange)
        switch toneMapping {
        case .none:
            try container.encode("none", forKey: .toneMapping)
        case .compositor(let metadata):
            try container.encode("compositor", forKey: .toneMapping)
            try container.encode(metadata, forKey: .metadata)
        }
    }
}
