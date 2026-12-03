import FlowCLI
import Foundation
import Testing

struct OpenRequestTests {
    @Test(arguments: [
        OpenRequest(media: URL(filePath: "/Movies/clip.mkv")),
        OpenRequest(media: URL(filePath: "/Movies/a & b=c+d #1 影片?.mkv"), start: 90.5, paused: true, fullScreen: true),
        OpenRequest(media: URL(string: "https://example.com/a.m3u8?x=1&y=2")!, start: 0),
    ])
    func roundTrips(request: OpenRequest) {
        let link = request.url
        #expect(link.scheme == "flow" && link.host() == "open")
        #expect(OpenRequest(url: link) == request)
    }

    @Test func encodesTheMediaURLAsOneParameter() {
        let link = OpenRequest(media: URL(filePath: "/a&start=5.mkv")).url
        #expect(link.absoluteString == "flow://open?url=file%3A%2F%2F%2Fa%26start%3D5.mkv")
    }

    @Test(arguments: [
        "https://open?url=file:///a.mkv",
        "flow://play?url=file:///a.mkv",
        "flow://open",
        "flow://open?start=5",
        "flow://open?url=a.mkv",
    ])
    func rejects(link: String) throws {
        #expect(try OpenRequest(url: #require(URL(string: link))) == nil)
    }

    @Test func ignoresInvalidAndUnknownParameters() throws {
        let link = try #require(URL(string: "FLOW://Open?url=file:///a.mkv&start=-1&pause=no&fullscreen=true&volume=0"))
        #expect(OpenRequest(url: link) == OpenRequest(media: URL(filePath: "/a.mkv"), fullScreen: true))
    }
}
