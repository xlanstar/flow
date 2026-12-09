import FlowPlayerAPI
import Foundation
import Testing

struct ModulePlacementTests {
    /// As the manifest writes it, for MCP's `modules.list`.
    @Test(arguments: [
        (ModulePlacement.first, #""first""#), (.last, #""last""#), (.before("a.b"), #"{"before":"a.b"}"#), (.after("a.b"), #"{"after":"a.b"}"#),
    ])
    func encodesAsTheManifest(placement: ModulePlacement, json: String) throws {
        #expect(try String(decoding: JSONEncoder().encode(placement), as: UTF8.self) == json)
    }
}
