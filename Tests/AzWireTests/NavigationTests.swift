import XCTest
@testable import AzWire

/// Reconnect to the page on screen: the reconnect re-mounts the view the client
/// shows, which moves only when a navigate's reply puts its page on screen; a
/// navigate a down socket cannot carry waits for the page on screen to be live
/// again; and the fresh connections answering navigates no person issued are
/// bounded. Mirrors arizona's e2e/utils/json_client.js.
final class NavigationTests: XCTestCase {
    private let counterFrame = ##"{"d":["json_counter","0"],"f":"1M2KTR","s":["{\"type\":\"Column\",\"az\":\"1M2KTR-0\",\"az_view\":true,\"id\":",",\"children\":[{\"type\":\"Text\",\"az\":\"1M2KTR-1\",\"children\":[\"Count: \",{\"type\":\"#slot\",\"az\":\"1M2KTR-1t0\",\"children\":[","]}]},{\"type\":\"Button\",\"az\":\"1M2KTR-2\",\"on_tap\":[0,\"inc\"],\"children\":[\"+\"]},{\"type\":\"Button\",\"az\":\"1M2KTR-3\",\"on_tap\":[10,\"/json/menu\"],\"children\":[\"menu\"]}]}"]}"##

    private final class Recorder {
        var sockets: [MockTransport] = []
        var urls: [URL] = []
        var scheduled: [DispatchWorkItem] = []
        var delays: [Int] = []
        var now = 1_000_000
    }

    /// A client whose sockets, backoff timer and clock are under the test's control.
    private final class Harness {
        let client: AzClient
        let rec: Recorder

        init(path: String = "/json/counter") {
            let rec = Recorder()
            self.rec = rec
            client = AzClient(
                baseUrl: "http://localhost:4040",
                path: path,
                makeTransport: { url in
                    rec.urls.append(url)
                    let socket = MockTransport()
                    rec.sockets.append(socket)
                    return socket
                },
                runOnMain: { $0() },
                runAfter: { ms, item in
                    rec.delays.append(ms)
                    rec.scheduled.append(item)
                })
            client.clockMs = { rec.now }
        }

        var socketCount: Int { rec.sockets.count }
        var current: MockTransport { rec.sockets[rec.sockets.count - 1] }
        var currentUrl: String { rec.urls[rec.urls.count - 1].absoluteString }
        var lastDelay: Int { rec.delays[rec.delays.count - 1] }
        var liveReconnects: [DispatchWorkItem] { rec.scheduled.filter { !$0.isCancelled } }

        func runReconnects() {
            for item in liveReconnects { item.perform() }
        }
    }

    private let counterUrl = "_az_reconnect=1&_az_path=%2Fjson%2Fcounter"

    private func mount(ref: Int? = nil, effects: String? = nil) -> String {
        var frame = "{\"o\":[[8,\"json_counter\",\(counterFrame)]]"
        if let effects { frame += ",\"e\":\(effects)" }
        if let ref { frame += ",\"r\":\(ref)" }
        return frame + "}"
    }

    private func reply(ref: Int, effects: String) -> String {
        "{\"e\":\(effects),\"r\":\(ref)}"
    }

    /// The navigate frames a socket sent, decoded (an object's key order is not fixed).
    private func navFrames(_ socket: MockTransport) -> [JSONValue] {
        socket.sent.map { JSONValue.parse($0) }.filter { $0.arrayValue?.first?.stringValue == "navigate" }
    }

    private func navFrame(_ path: String, _ qs: String, _ ref: Int) -> JSONValue {
        .array([.string("navigate"), .object(["path": .string(path), "qs": .string(qs)]), .int(ref)])
    }

    /// The reply ref of the last navigate a socket sent.
    private func lastRef(_ socket: MockTransport) -> Int {
        navFrames(socket).last!.arrayValue![2].intValue!
    }

    private func openAndMount(_ h: Harness) {
        h.current.simulateOpen()
        h.current.simulateText(mount())
    }

    private func connected() -> Harness {
        let h = Harness()
        h.client.connect()
        openAndMount(h)
        XCTAssertEqual(h.client.status, .connected)
        return h
    }

    // MARK: - Reply refs (R5)

    func testNavigateFramesCarryAReplyRef() {
        let h = connected()

        h.client.navigate("/next?a=1")
        h.client.navigate("/other")

        XCTAssertEqual(navFrames(h.current), [navFrame("/next", "a=1", 1), navFrame("/other", "", 2)])
        XCTAssertEqual(Set(h.client.navOwed.keys), [1, 2])
    }

    func testAReplySettlesItsNavigate() {
        let h = connected()
        h.client.navigate("/next")

        h.current.simulateText(mount(ref: 1))

        XCTAssertTrue(h.client.navOwed.isEmpty)
    }

    // A frame carrying no ref (a push), or a ref nothing owes, settles nothing.
    func testAFrameWithoutItsRefSettlesNothing() {
        let h = connected()
        h.client.navigate("/next")

        h.current.simulateText(mount())
        h.current.simulateText(mount(ref: 7))

        XCTAssertEqual(Set(h.client.navOwed.keys), [1])
        XCTAssertEqual(h.client.shownPath, "/json/counter")
    }

    // MARK: - The reconnect URL follows the page on screen (R4)

    func testSendingANavigateDoesNotMoveTheReconnect() {
        let h = connected()
        h.client.navigate("/next?a=1")

        h.current.simulateClose(1006)
        h.runReconnects()

        XCTAssertTrue(h.currentUrl.hasSuffix(counterUrl), h.currentUrl)
    }

    func testAReplyThatMountsMovesTheReconnectKeepingTheQuery() {
        let h = connected()
        h.client.navigate("/next?a=1")
        h.current.simulateText(mount(ref: 1))

        XCTAssertEqual(h.client.shownPath, "/next")
        XCTAssertEqual(h.client.shownQs, "a=1")
        h.current.simulateClose(1006)
        h.runReconnects()

        XCTAssertTrue(h.currentUrl.hasSuffix("_az_reconnect=1&_az_path=%2Fnext&a=1"), h.currentUrl)
    }

    // The page on screen keeps its query as written, so the reconnect re-encodes
    // it pair by pair. Appended raw, a character a URL cannot hold made the whole
    // URL re-encode (`_az_path=%252Fs`) or fail to parse, and a `#` cut the rest
    // off as a fragment. Each expected query decodes to the pairs the reference
    // client's `URLSearchParams` dials (which writes a space as `+`).
    func testTheReconnectReEncodesTheQueryOfThePageOnScreen() {
        let cases = [
            ("/s?q=a b", "q=a%20b"),
            ("/s?q=José", "q=Jos%C3%A9"),
            ("/s?r=100%", "r=100%25"),
            ("/s?q=a+b&x", "q=a%20b&x="),
            ("/s?q=1#sec", "q=1%23sec"),
            ("/s?p=|\"{}", "p=%7C%22%7B%7D"),
            ("/s?a=%zz%41", "a=%25zzA"),
        ]
        for (target, query) in cases {
            let h = connected()
            h.client.navigate(target)
            h.current.simulateText(mount(ref: 1))
            h.current.simulateClose(1006)
            h.runReconnects()

            XCTAssertEqual(h.currentUrl, "ws://localhost:4040/ws?_az_reconnect=1&_az_path=%2Fs&\(query)", target)
            let azPath = URLComponents(string: h.currentUrl)?.queryItems?.first { $0.name == "_az_path" }?.value
            XCTAssertEqual(azPath, "/s", target)
        }
    }

    // The launch path is a page too: its query rides as plain params, not in
    // `_az_path`, where the server would read it as part of the route.
    func testTheLaunchPathsQueryRidesAsParams() {
        let h = Harness(path: "/json/b?q=1#sec")

        h.client.connect()

        XCTAssertEqual(h.currentUrl, "ws://localhost:4040/ws?_az_reconnect=1&_az_path=%2Fjson%2Fb&q=1%23sec")
    }

    // The framework keys lead, so a page query naming one cannot override them
    // (the server reads a key's first value); the page's own pairs ride as
    // written after them, as the reference client dials.
    func testTheFrameworkKeysLeadThePagesQuery() {
        let h = Harness(path: "/p?_az_reconnect=0&_az_path=/other&x=1")

        h.client.connect()

        XCTAssertEqual(
            h.currentUrl,
            "ws://localhost:4040/ws?_az_reconnect=1&_az_path=%2Fp&_az_reconnect=0&_az_path=%2Fother&x=1")
    }

    // A reply that navigates again (a halt redirect) did not put its page on
    // screen: nothing moves until the redirect's own reply mounts.
    func testAReplyThatNavigatesAgainMovesNothing() {
        let h = connected()
        h.client.navigate("/gated")

        h.current.simulateText(reply(ref: 1, effects: ##"[[10,"/login"]]"##))

        XCTAssertEqual(h.client.shownPath, "/json/counter")
        XCTAssertEqual(navFrames(h.current).last, navFrame("/login", "", 2))

        h.current.simulateText(mount(ref: 2))
        XCTAssertEqual(h.client.shownPath, "/login")
    }

    // A full navigate answering it did not put the page on screen either.
    func testAReplyWithAFullNavigateMovesOnlyToTheFullTarget() {
        let h = connected()
        h.client.navigate("/gated")

        h.current.simulateText(reply(ref: 1, effects: ##"[[10,"/gated",{"full":true}]]"##))

        XCTAssertEqual(h.socketCount, 2)
        XCTAssertTrue(h.currentUrl.hasSuffix("_az_reconnect=1&_az_path=%2Fgated"), h.currentUrl)
    }

    // A navigate naming only a fragment of the reply's own page asks nothing of
    // the server, so the reply still put its page on screen.
    func testAReplyNamingOnlyAFragmentOfItsPagePutsItOnScreen() {
        let h = connected()
        h.client.navigate("/next")

        h.current.simulateText(mount(ref: 1, effects: ##"[[10,"#top"]]"##))

        XCTAssertEqual(h.client.shownPath, "/next")
        XCTAssertEqual(navFrames(h.current), [navFrame("/next", "", 1)], "the fragment is not sent")
    }

    // MARK: - The pending navigation (R6)

    func testNavigateWhileDownIsSentAfterTheResyncLastOneWinning() {
        let h = connected()
        h.current.simulateClose(1006)

        h.client.navigate("/a")
        h.client.navigate("/b?x=1")
        XCTAssertEqual(h.client.pendingNav?.target, "/b?x=1")

        h.runReconnects()
        XCTAssertTrue(h.currentUrl.hasSuffix(counterUrl), "the reconnect dials the page on screen")
        h.current.simulateOpen()
        XCTAssertEqual(navFrames(h.current), [], "nothing before the resync puts the page back")

        h.current.simulateText(mount())

        XCTAssertEqual(navFrames(h.current), [navFrame("/b", "x=1", 1)])
        XCTAssertNil(h.client.pendingNav)
    }

    func testANavigateOwedWhenTheSocketClosedIsSentAgainAfterTheResync() {
        let h = connected()
        h.client.navigate("/a")
        h.client.navigate("/b")

        h.current.simulateClose(1006)
        XCTAssertEqual(h.client.pendingNav?.target, "/b", "the last owed navigate is pending")
        XCTAssertEqual(h.client.pendingNav?.lost, true)
        h.runReconnects()
        openAndMount(h)

        XCTAssertEqual(navFrames(h.current), [navFrame("/b", "", 3)])
    }

    func testANavigateToThePageOnScreenWhileDownDropsThePendingOne() {
        let h = connected()
        h.current.simulateClose(1006)
        h.client.navigate("/a")

        h.client.navigate("/json/counter")

        XCTAssertNil(h.client.pendingNav)
        h.runReconnects()
        openAndMount(h)
        XCTAssertEqual(navFrames(h.current), [])
    }

    // A navigation sent live supersedes the pending one.
    func testANavigateSentLiveSupersedesThePendingOne() {
        let h = connected()
        h.current.simulateClose(1006)
        h.client.navigate("/a")
        h.runReconnects()
        h.current.simulateOpen()

        // The socket is open but has not mounted yet: a live navigate goes out.
        h.client.navigate("/b")
        XCTAssertNil(h.client.pendingNav)
        h.current.simulateText(mount())

        XCTAssertEqual(navFrames(h.current), [navFrame("/b", "", 1)])
    }

    // A navigate to the page on screen, owed when the socket closed, is pending;
    // the reconnect mounts that very page, so there is nothing left to send.
    func testAPendingNavigateNamingThePageOnScreenIsDroppedAtTheResync() {
        let h = connected()
        h.client.navigate("/json/counter")
        XCTAssertEqual(navFrames(h.current), [navFrame("/json/counter", "", 1)])

        h.current.simulateClose(1006)
        XCTAssertEqual(h.client.pendingNav?.target, "/json/counter")
        h.runReconnects()
        openAndMount(h)

        XCTAssertEqual(navFrames(h.current), [])
        XCTAssertNil(h.client.pendingNav)
    }

    func testAPendingNavigationIsDroppedOnClose() {
        let h = connected()
        h.current.simulateClose(1006)
        h.client.navigate("/a")

        h.client.close()
        h.client.navigate("/b")

        XCTAssertNil(h.client.pendingNav)
        XCTAssertEqual(h.socketCount, 1)
    }

    // A navigate still owed its reply at close() is gone with the socket: the
    // next connect neither sends it nor makes it pending when that socket drops.
    func testANavigateOwedAtCloseIsNotCarriedToTheNextConnect() {
        let h = connected()
        h.client.navigate("/b")
        XCTAssertEqual(Set(h.client.navOwed.keys), [1])

        h.client.close()
        h.client.connect()
        openAndMount(h)

        XCTAssertEqual(navFrames(h.current), [])
        XCTAssertNil(h.client.pendingNav)
        XCTAssertEqual(h.client.status, .connected)

        h.current.simulateClose(1006)
        XCTAssertEqual(h.liveReconnects.count, 1, "the drop schedules a reconnect")
        XCTAssertNil(h.client.pendingNav, "nothing owed becomes pending")
        h.runReconnects()
        openAndMount(h)
        XCTAssertEqual(navFrames(h.current), [])
    }

    // A close ends that session, not the client: connecting again opens one whose
    // open and frames count, while the closed socket's still do not.
    func testConnectAfterCloseStartsANewSession() {
        let h = connected()
        let old = h.current
        h.client.close()
        h.client.connect()
        XCTAssertEqual(h.socketCount, 2)

        h.current.simulateOpen()
        XCTAssertEqual(h.current.sent.filter { $0.hasPrefix("[\"cached_fps\"") }.count, 1)
        h.current.simulateText(mount().replacingOccurrences(of: "\"0\"]", with: "\"3\"]"))
        XCTAssertTrue(flatText(h.client.root!).contains("Count: 3"))

        old.simulateText(mount().replacingOccurrences(of: "\"0\"]", with: "\"7\"]"))
        XCTAssertTrue(flatText(h.client.root!).contains("Count: 3"))

        h.client.navigate("/b")
        XCTAssertEqual(navFrames(h.current).count, 1, "a navigate goes out")
        h.current.simulateClose(1006)
        h.runReconnects()
        XCTAssertEqual(h.socketCount, 3, "a drop reconnects")
    }

    // MARK: - Connecting fresh (R7)

    func testANavigateBeforeAnySocketConnectsFreshToItsPage() {
        let h = Harness()

        h.client.navigate("/json/menu?tab=b")

        XCTAssertEqual(h.socketCount, 1)
        XCTAssertTrue(h.currentUrl.hasSuffix("_az_reconnect=1&_az_path=%2Fjson%2Fmenu&tab=b"), h.currentUrl)
    }

    func testANavigateBeforeTheFirstMountConnectsFreshToItsPage() {
        let h = Harness()
        h.client.connect() // still connecting: nothing proves a socket will open
        let first = h.current

        h.client.navigate("/a")

        XCTAssertEqual(first.closedWith, 1000)
        XCTAssertEqual(h.socketCount, 2)
        XCTAssertTrue(h.currentUrl.hasSuffix("_az_reconnect=1&_az_path=%2Fa"), h.currentUrl)
    }

    func testAPendingNavigateConnectsFreshAfterA1000Close() {
        let h = connected()
        h.client.navigate("/a")

        h.current.simulateClose(1000)

        XCTAssertTrue(h.liveReconnects.isEmpty, "no reconnect follows a 1000")
        XCTAssertEqual(h.socketCount, 2)
        XCTAssertTrue(h.currentUrl.hasSuffix("_az_reconnect=1&_az_path=%2Fa"), h.currentUrl)
    }

    func testANavigateAfterA1000CloseConnectsFresh() {
        let h = connected()
        h.current.simulateClose(1000)
        XCTAssertEqual(h.socketCount, 1)

        h.client.navigate("/b")

        XCTAssertEqual(h.socketCount, 2)
        XCTAssertTrue(h.currentUrl.hasSuffix("_az_reconnect=1&_az_path=%2Fb"), h.currentUrl)
    }

    // An attempt started after the pend that fails without opening: no socket is
    // about to carry the navigation, so it connects fresh to its page.
    func testAFailedAttemptStartedAfterThePendConnectsFresh() {
        let h = connected()
        h.current.simulateClose(1006)
        h.client.navigate("/a")
        h.runReconnects()
        XCTAssertEqual(h.socketCount, 2)

        h.current.simulateClose(1006) // never opened

        XCTAssertEqual(h.socketCount, 3)
        XCTAssertTrue(h.currentUrl.hasSuffix("_az_reconnect=1&_az_path=%2Fa"), h.currentUrl)
        XCTAssertTrue(h.liveReconnects.isEmpty)
    }

    // One pended while an attempt is in flight waits for the next attempt, so a
    // resync still wins when the socket comes back first.
    func testAnAttemptInFlightWhenPendedDoesNotCount() {
        let h = connected()
        h.current.simulateClose(1006)
        h.runReconnects()
        h.client.navigate("/a")

        h.current.simulateClose(1006)
        XCTAssertEqual(h.socketCount, 2, "backs off instead")
        h.runReconnects()
        XCTAssertTrue(h.currentUrl.hasSuffix(counterUrl), h.currentUrl)

        h.current.simulateClose(1006)
        XCTAssertTrue(h.currentUrl.hasSuffix("_az_reconnect=1&_az_path=%2Fa"), h.currentUrl)
    }

    // One a close lost connects fresh only once an attempt at the backoff's cap
    // fails, so an ordinary restart has the whole backoff to come back.
    func testACloseLostNavigateConnectsFreshOnlyAfterAnAttemptAtTheCapFails() {
        let h = connected()
        h.client.navigate("/a")
        h.current.simulateClose(1006)

        // The attempts below the cap dial the page on screen and back off; the
        // first one scheduled at the cap (10 s) failing is what connects fresh.
        for attempt in 0...3 {
            h.runReconnects()
            XCTAssertTrue(h.currentUrl.hasSuffix(counterUrl), "attempt \(attempt): \(h.currentUrl)")
            h.current.simulateClose(1006)
        }

        XCTAssertEqual(h.socketCount, 6)
        XCTAssertTrue(h.currentUrl.hasSuffix("_az_reconnect=1&_az_path=%2Fa"), h.currentUrl)
    }

    // MARK: - Newer wins (R8)

    func testTheReplyToAnOlderNavigateRunsNoNavigation() {
        let h = connected()
        h.client.navigate("/a")
        h.client.navigate("/b")

        h.current.simulateText(reply(ref: 1, effects: ##"[[0,"saved"],[10,"/login"],[10,"/x",{"full":true}]]"##))

        XCTAssertEqual(navFrames(h.current), [navFrame("/a", "", 1), navFrame("/b", "", 2)])
        XCTAssertEqual(h.socketCount, 1, "no full navigate either")
        XCTAssertEqual(h.current.sent.last, #"["json_counter","saved",{}]"#, "other effects still run")
        XCTAssertEqual(h.client.shownPath, "/json/counter")

        h.current.simulateText(mount(ref: 2))
        XCTAssertEqual(h.client.shownPath, "/b")
    }

    func testOnlyABareNavigateIsANavigation() {
        XCTAssertTrue(isNavigation(.array([.int(10), .string("/a")])))
        XCTAssertFalse(isNavigation(.array([.int(0), .string("ev")])))
        // A transition and a patch are web-only effects the client skips.
        XCTAssertFalse(isNavigation(.array([.int(18), .array([.int(10), .string("/a")])])))
    }

    // MARK: - Fragments of the page on screen (R10)

    func testANavigateEffectToAFragmentOfThePageOnScreenIsNotSent() {
        let h = connected()

        h.current.simulateText(##"{"e":[[10,"#top"],[10,"/json/counter#x"],[10,"/elsewhere#x"]]}"##)

        XCTAssertEqual(navFrames(h.current), [navFrame("/elsewhere#x", "", 1)])
    }

    func testAFullNavigateToAFragmentOfThePageOnScreenStillConnectsFresh() {
        let h = connected()

        h.current.simulateText(##"{"e":[[10,"#top",{"full":true}]]}"##)

        XCTAssertEqual(h.socketCount, 2)
    }

    func testFragmentOf() {
        XCTAssertTrue(fragmentOf("#a", path: "/p", qs: "q=1"))
        XCTAssertTrue(fragmentOf("#", path: "/p", qs: ""))
        XCTAssertTrue(fragmentOf("/p?q=1#a", path: "/p", qs: "q=1"))
        XCTAssertTrue(fragmentOf("?q=1#a", path: "/p", qs: "q=1"))
        XCTAssertFalse(fragmentOf("/p?q=1", path: "/p", qs: "q=1"), "no fragment")
        XCTAssertFalse(fragmentOf("/p#a", path: "/p", qs: "q=1"), "another query")
        XCTAssertFalse(fragmentOf("/p?#a", path: "/p", qs: ""), "an empty query is still a query")
        XCTAssertFalse(fragmentOf("/q#a", path: "/p", qs: ""), "another path")
        XCTAssertTrue(fragmentOf("/a/../p#x", path: "/p", qs: ""), "dot segments resolve")
        XCTAssertTrue(fragmentOf("?q=1#x", path: "/a", qs: "q=1"), "a query-only reference keeps the path")
        XCTAssertTrue(fragmentOf("#x", path: "/a b", qs: ""))
        // A page or reference written with what a URL escapes compares escaped.
        XCTAssertTrue(fragmentOf("/café#x", path: "/café", qs: ""))
        XCTAssertTrue(fragmentOf("/caf%C3%A9#x", path: "/café", qs: ""))
        XCTAssertTrue(fragmentOf("/a b#x", path: "/a b", qs: ""))
        XCTAssertTrue(fragmentOf("/p?q=a b#x", path: "/p", qs: "q=a b"))
        XCTAssertTrue(fragmentOf("/p?q=a%20b#x", path: "/p", qs: "q=a b"))
        XCTAssertTrue(fragmentOf("/p?q=100%#x", path: "/p", qs: "q=100%"))
        XCTAssertFalse(fragmentOf("/café#x", path: "/cafe", qs: ""))
        // Escaped by the WHATWG sets: `'` in a query, not in a path.
        XCTAssertTrue(fragmentOf("?q=%27#x", path: "/p", qs: "q='"))
        XCTAssertTrue(fragmentOf("/p?q='#x", path: "/p", qs: "q=%27"))
        XCTAssertFalse(fragmentOf("/a%27b#x", path: "/a'b", qs: ""))
        // A `\` in the path reads as `/`; tab, CR and LF are dropped.
        XCTAssertTrue(fragmentOf("/a\\b#x", path: "/a/b", qs: ""))
        XCTAssertTrue(fragmentOf("/a/b#x", path: "/a\\b", qs: ""))
        XCTAssertTrue(fragmentOf("/p\t#x", path: "/p", qs: ""))
        XCTAssertTrue(fragmentOf("/p#x", path: "/p\r\n", qs: ""))
    }

    // MARK: - Bounding fresh connections no person asked for (R11)

    /// Drive one loop turn: the view navigates on its own, and the server answers
    /// with a full navigate. Returns whether the fresh connection opened at once.
    @discardableResult
    private func noInputFullNavigate(_ h: Harness, userInput: Bool = false) -> Bool {
        if userInput { h.client.noteUserInput() }
        h.client.navigate("/a")
        let before = h.socketCount
        h.current.simulateText(reply(ref: lastRef(h.current), effects: ##"[[10,"/a",{"full":true}]]"##))
        guard h.socketCount > before else { return false }
        openAndMount(h)
        return true
    }

    func testFreshConnectionsAnsweringNavigatesWithNoInputAreBounded() {
        let h = connected()
        for i in 0..<navLoadMax {
            XCTAssertTrue(noInputFullNavigate(h), "load \(i) is within the bound")
        }

        XCTAssertFalse(noInputFullNavigate(h), "past the bound the load waits")
        XCTAssertTrue(h.client.delayedReopen)
        XCTAssertEqual(h.lastDelay, navLoadFailsafeMs)
        XCTAssertEqual(h.client.status, .connecting)

        h.runReconnects()
        XCTAssertFalse(h.client.delayedReopen)
        XCTAssertTrue(h.currentUrl.hasSuffix("_az_reconnect=1&_az_path=%2Fa"), h.currentUrl)
    }

    // A bounded fresh connection waiting its delay has no socket to report a
    // close, so close() itself leaves it disconnected.
    func testCloseWhileABoundedFreshConnectionWaitsDisconnects() {
        let h = connected()
        for _ in 0..<navLoadMax { noInputFullNavigate(h) }
        XCTAssertFalse(noInputFullNavigate(h))
        var changes = 0
        h.client.onChange = { changes += 1 }

        h.client.close()

        XCTAssertEqual(h.client.status, .disconnected)
        XCTAssertEqual(changes, 1)
        XCTAssertFalse(h.client.delayedReopen)
        XCTAssertTrue(h.liveReconnects.isEmpty)
    }

    // A real transport reports its close later: a frame it queued meanwhile must
    // not run, nor reopen a socket, after close().
    func testAFrameQueuedBeforeCloseOpensNoSocket() {
        let h = connected()
        let socket = h.current
        let reportClose = socket.onClose
        socket.onClose = nil

        h.client.close()
        socket.simulateText(##"{"e":[[0,"saved"],[10,"/a",{"full":true}]]}"##)
        reportClose?(1000)

        XCTAssertEqual(socket.closedWith, 1000)
        XCTAssertFalse(socket.sent.contains { $0.contains("saved") }, "the frame did not run")
        XCTAssertEqual(h.socketCount, 1)
        XCTAssertEqual(h.client.status, .disconnected)
        XCTAssertEqual(h.client.shownPath, "/json/counter")
    }

    // Nor does a full navigate a tap still fires on the view left on screen.
    func testAFullNavigateAfterCloseOpensNoSocket() {
        let h = connected()
        h.client.close()

        h.client.reload("/a")

        XCTAssertEqual(h.socketCount, 1)
        XCTAssertEqual(h.client.status, .disconnected)
    }

    func testFreshConnectionsAnsweringAPersonsNavigateAreNotBounded() {
        let h = connected()
        for i in 0...(navLoadMax + 2) {
            XCTAssertTrue(noInputFullNavigate(h, userInput: true), "load \(i)")
        }
        XCTAssertTrue(h.liveReconnects.isEmpty)
    }

    func testAPersonsNavigateDuringTheDelayConnectsAtOnce() {
        let h = connected()
        for _ in 0..<navLoadMax { noInputFullNavigate(h) }
        XCTAssertFalse(noInputFullNavigate(h))
        let count = h.socketCount

        // No person: it waits for the delayed connection, as a pending navigation.
        h.client.navigate("/other")
        XCTAssertEqual(h.socketCount, count)
        XCTAssertEqual(h.client.pendingNav?.target, "/other")

        h.client.noteUserInput()
        h.client.navigate("/mine")

        XCTAssertEqual(h.socketCount, count + 1)
        XCTAssertTrue(h.currentUrl.hasSuffix("_az_reconnect=1&_az_path=%2Fmine"), h.currentUrl)
        XCTAssertFalse(h.client.delayedReopen)
        XCTAssertTrue(h.liveReconnects.isEmpty, "the delayed connection is cancelled")
    }

    // The slow state sticks while the last load is slow and less than the quiet
    // period old, so a loop slower than the window stays at one load per 30 s.
    func testTheSlowStateSticksUntilAQuietPeriodPasses() {
        let h = Harness()
        h.rec.now = 0
        for _ in 0..<navLoadMax { XCTAssertEqual(h.client.navLoadDelay(), 0) }

        h.rec.now = 290_000
        XCTAssertEqual(h.client.navLoadDelay(), navLoadFailsafeMs, "the eleventh in the window")

        // The first ten left the window, but the last load is slow and recent.
        h.rec.now = 300_001
        XCTAssertEqual(h.client.navLoadDelay(), navLoadFailsafeMs)

        h.rec.now = 360_000
        XCTAssertEqual(h.client.navLoadDelay(), navLoadFailsafeMs, "29 999 ms after the last")

        h.rec.now = 420_000
        XCTAssertEqual(h.client.navLoadDelay(), 0, "a quiet period passed")
    }

    func testATapIsUserInputAndAMountClearsIt() {
        let h = connected()
        XCTAssertFalse(h.client.userActed)

        let inc = childNodes(h.client.root!).first { $0.props["on_tap"]?.arrayValue?[1].stringValue == "inc" }
        h.client.tap(inc!)
        XCTAssertTrue(h.client.userActed)

        h.current.simulateText(mount())
        XCTAssertFalse(h.client.userActed)
    }

    // A navigate reply's mount keeps its navigate's input, so a person's chain
    // through a live hop stays theirs.
    func testANavigatesReplyMountKeepsItsInput() {
        let h = connected()
        let menu = childNodes(h.client.root!).first { $0.props["on_tap"]?.arrayValue?.first?.intValue == 10 }
        h.client.tap(menu!)
        XCTAssertEqual(navFrames(h.current), [navFrame("/json/menu", "", 1)])

        h.current.simulateText(mount(ref: 1))

        XCTAssertTrue(h.client.userActed)
    }
}
