import XCTest
@testable import AzWire

/// Outgoing frames the client cannot send are reported, not silently lost. A tap
/// whose event never left the device looks exactly like one the server ignored,
/// so without the report an e2e failure cannot say which side dropped it.
final class SendTests: XCTestCase {
    private let mount = ##"{"o":[[8,"v",{"d":["v"],"f":"F1","s":["{\"type\":\"Column\",\"az\":\"F1-0\",\"az_view\":true,\"id\":","}"]}]]}"##

    private var warnings: [String] = []
    private var savedSink: ((String) -> Void)!

    override func setUp() {
        warnings = []
        savedSink = azWarnSink
        azWarnSink = { [unowned self] in self.warnings.append($0) }
    }

    override func tearDown() {
        azWarnSink = savedSink
    }

    private func client(_ socket: MockTransport) -> AzClient {
        AzClient(
            baseUrl: "http://localhost:4040",
            path: "/native/v",
            makeTransport: { _ in socket },
            runOnMain: { $0() },
            runAfter: { _, _ in })
    }

    func testEventBeforeAnyViewMountedIsReported() {
        let socket = MockTransport()
        let c = client(socket)
        c.connect()
        socket.simulateOpen()

        c.pushEvent("inc")

        XCTAssertEqual(socket.sent.count, 1, "only the cached_fps announcement goes out")
        XCTAssertEqual(warnings, [#"event "inc" dropped: no view mounted yet"#])
    }

    func testEventAfterTheSocketDroppedIsReported() {
        let socket = MockTransport()
        let c = client(socket)
        c.connect()
        socket.simulateOpen()
        socket.simulateText(mount)
        socket.simulateClose(1006)

        c.pushEvent("inc")

        XCTAssertEqual(socket.sent.count, 1, "the event must not reach the dead socket")
        XCTAssertEqual(warnings, [#"frame dropped: no socket: ["v","inc",{}]"#])
    }

    // A socket that has not opened yet carries nothing: a frame handed to it has
    // no reply coming if the handshake fails, so it is reported, not sent.
    func testEventWhileTheSocketIsConnectingIsReported() {
        var sockets: [MockTransport] = []
        let c = AzClient(
            baseUrl: "http://localhost:4040",
            path: "/native/v",
            makeTransport: { _ in let m = MockTransport(); sockets.append(m); return m },
            runOnMain: { $0() },
            runAfter: { _, item in item.perform() })
        c.connect()
        sockets[0].simulateOpen()
        sockets[0].simulateText(mount)
        sockets[0].simulateClose(1006) // the reconnect runs at once, still connecting

        c.pushEvent("inc")

        XCTAssertEqual(sockets.count, 2)
        XCTAssertEqual(sockets[1].sent, [], "nothing reaches a socket before it opens")
        XCTAssertEqual(warnings, [#"frame dropped: no socket: ["v","inc",{}]"#])
    }

    func testEventOnAMountedViewIsSentWithoutAReport() {
        let socket = MockTransport()
        let c = client(socket)
        c.connect()
        socket.simulateOpen()
        socket.simulateText(mount)

        c.pushEvent("inc")

        XCTAssertEqual(socket.sent.last, #"["v","inc",{}]"#)
        XCTAssertEqual(warnings, [])
    }
}
