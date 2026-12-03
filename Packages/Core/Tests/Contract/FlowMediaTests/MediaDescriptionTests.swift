import FlowMedia
import Testing

struct FrameGeometryTests {
    @Test(arguments: [(0, Rotation.none), (90, .clockwise90), (-90, .clockwise270), (450, .clockwise90), (360, .none)])
    func rotationNormalizesDegrees(degrees: Int, expected: Rotation) {
        #expect(Rotation(degrees: degrees) == expected)
    }

    @Test func rotationRejectsNonQuarterTurns() {
        #expect(Rotation(degrees: 45) == nil)
    }

    @Test func rotationsCompose() {
        #expect(Rotation.clockwise270.adding(.clockwise180) == .clockwise90)
    }

    @Test func displaySizeAppliesAspectRatioThenRotation() {
        let anamorphic = FrameGeometry(pixelAspectRatio: PixelAspectRatio(4, 3))
        #expect(anamorphic.displaySize(for: PixelSize(width: 1440, height: 1080)) == PixelSize(width: 1920, height: 1080))
        let rotated = FrameGeometry(rotation: .clockwise90)
        #expect(rotated.displaySize(for: PixelSize(width: 1920, height: 1080)) == PixelSize(width: 1080, height: 1920))
    }
}

struct ColorInfoTests {
    @Test func h273CodesRoundTrip() {
        for primaries in ColorPrimaries.allCases { #expect(ColorPrimaries(h273: primaries.h273) == primaries) }
        for transfer in TransferCharacteristics.allCases { #expect(TransferCharacteristics(h273: transfer.h273) == transfer) }
        for matrix in MatrixCoefficients.allCases { #expect(MatrixCoefficients(h273: matrix.h273) == matrix) }
        for location in ChromaLocation.allCases { #expect(ChromaLocation(h273: location.h273) == location) }
        #expect(ColorPrimaries(h273: 3) == .unspecified)
    }

    @Test func resolvesUnspecifiedBySize() {
        let hd = ColorInfo().resolved(for: PixelSize(width: 1920, height: 1080))
        #expect(hd.matrix == .bt709 && hd.primaries == .bt709 && hd.chromaLocation == .left)
        let sd = ColorInfo().resolved(for: PixelSize(width: 720, height: 480))
        #expect(sd.matrix == .smpte170m && sd.primaries == .smpte170m)
        let explicit = ColorInfo(matrix: .bt2020NCL).resolved(for: PixelSize(width: 640, height: 360))
        #expect(explicit.matrix == .bt2020NCL)
    }
}

struct ChromaFormatTests {
    @Test(arguments: [
        (0, ChromaFormat?.some(.monochrome)), (1, .yuv420), (2, .yuv422), (3, .yuv444), (4, nil), (-1, nil),
    ])
    func chromaFormatIDC(idc: Int, expected: ChromaFormat?) {
        #expect(ChromaFormat(chromaFormatIDC: idc) == expected)
    }

    @Test(arguments: [
        (ChromaFormat.monochrome, "4:0:0"), (.yuv420, "4:2:0"), (.yuv422, "4:2:2"), (.yuv444, "4:4:4"),
        (.subsampled(log2Horizontal: 2, log2Vertical: 0), "4:1:1"), (.subsampled(log2Horizontal: 0, log2Vertical: 1), "4:4:0"),
    ])
    func notation(format: ChromaFormat, expected: String) {
        #expect(format.description == expected)
    }
}

struct OutputColorTests {
    static let metadata = HDRMetadata(displayLuminance: 0.0001...1000, maxCLL: 1000)

    @Test func compositorMapsOnlyPQOrHLG() {
        #expect(OutputColor(primaries: .bt709, transfer: .bt709).isValid)
        #expect(OutputColor(primaries: .bt2020, transfer: .smpte2084).isValid)
        #expect(OutputColor(primaries: .bt2020, transfer: .smpte2084, toneMapping: .compositor(Self.metadata)).isValid)
        #expect(OutputColor(primaries: .bt2020, transfer: .aribStdB67, toneMapping: .compositor(HDRMetadata())).isValid)
        #expect(!OutputColor(primaries: .bt709, transfer: .srgb, toneMapping: .compositor(HDRMetadata())).isValid)
    }

    @Test func hlgCarriesNoStaticMetadata() {
        #expect(!OutputColor(primaries: .bt2020, transfer: .aribStdB67, toneMapping: .compositor(Self.metadata)).isValid)
    }
}

struct ChannelLayoutTests {
    @Test func channelCountIsOnePerPositionOrTheKnownCount() {
        #expect(ChannelLayout.mono.channelCount == 1)
        #expect(ChannelLayout.stereo.channelCount == 2)
        #expect(ChannelLayout.positions([.frontLeft, .frontRight, .frontCenter, .lowFrequency, .sideLeft, .sideRight]).channelCount == 6)
        #expect(ChannelLayout.positions(ChannelPositions(rawValue: 1 << 35)).channelCount == 1, "A position without a constant")
        #expect(AudioFormat(codec: .aac, sampleRate: 48_000, channelLayout: .unknown(count: 8)).channelCount == 8)
    }
}
