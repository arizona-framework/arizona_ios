import Foundation
import Dispatch

/// Connection state, for a "connecting" / "no connection" UI placeholder.
public enum ConnStatus: Equatable, Sendable {
    case connecting
    case connected
    case disconnected
}

/// Reconnect backoff: step delays (ms) by attempt, capped at 10s, with +/-20%
/// jitter. Pure -> testable without a socket. Mirrors the reference client.
public func backoffDelayMs(_ attempt: Int) -> Int {
    let delays = [1000, 2000, 5000, 10000]
    let base = attempt < delays.count ? delays[attempt] : 10000
    return Int((Double(base) * (0.8 + Double.random(in: 0..<1) * 0.4)).rounded())
}

/// Close codes (must match arizona_socket.erl): a crash after the mount, a failed mount.
private let wsCloseCrash = 4500
private let wsCloseMountFailed = 4501
/// A view that crashes within this long of its mount does not reset the backoff.
private let crashStableMs = 10_000

/// Whether a close resets the reconnect backoff: only after a working session --
/// one that mounted (`mountedAt` non-nil), did not fail to mount, and did not
/// crash right after its last mount -- so a view that crashes right after every
/// remount keeps backing off. Mirrors the browser worker.
func resetsBackoff(code: Int, mountedAt: Int?, now: Int) -> Bool {
    guard let mountedAt, code != wsCloseMountFailed else { return false }
    return code != wsCloseCrash || now - mountedAt >= crashStableMs
}

func nowMs() -> Int { Int(Date().timeIntervalSince1970 * 1000) }

/// The first reconnect attempt index whose backoff delay is the cap (10 s).
let backoffCapAttempt = 3

// The fresh connections that answer navigates issued with no user input are
// bounded (mirrors navLoadDelay in assets/js/arizona-connection.js): past
// `navLoadMax` within `navLoadWindowMs` each waits `navLoadFailsafeMs`, and that
// slow state sticks until `navLoadQuietMs` passes with none. Two pages whose
// navigates fail over the socket but mount fresh, each navigating to the other
// on connect, would otherwise reconnect to each other as fast as the server
// answers.
let navLoadWindowMs = 300_000
let navLoadMax = 10
let navLoadFailsafeMs = 30_000
let navLoadQuietMs = 30_000

/// Split a navigation target into its path and query (the part after the first
/// `?`, empty when there is none), as the navigate frame carries them.
func splitTarget(_ target: String) -> (path: String, qs: String) {
    let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    return (parts[0], parts.count > 1 ? parts[1] : "")
}

/// Is `c` a navigation this client runs? Only a bare navigate is one: a
/// `transition` (and whatever it wraps) and a `patch` are web-only effects the
/// client skips, like every effect but push_event and navigate.
func isNavigation(_ c: JSONValue) -> Bool {
    c.arrayValue?.first?.intValue == Effect.navigate
}

/// Does an effect list navigate away from the page `path`/`qs`, the page a
/// navigate's reply answers for? Such a reply is itself a navigation (a redirect,
/// a full navigate), so the page it asked for did not go on screen. One that only
/// names a fragment of that page, and is no full navigate, has nothing to ask the
/// server. A reply whose navigation this client skips put its page on screen.
func navigates(_ effects: [JSONValue]?, path: String, qs: String) -> Bool {
    (effects ?? []).contains { c in
        guard isNavigation(c), let a = c.arrayValue else { return false }
        if a.count > 2, a[2]["full"]?.boolValue == true { return true }
        guard a.count > 1, let url = a[1].stringValue else { return true }
        return !fragmentOf(url, path: path, qs: qs)
    }
}

/// Does `url`, resolved against the page `path`/`qs`, name a fragment of it (the
/// same path and query, an empty one included)? A native client has no `<base>`:
/// the page is the base its URLs resolve against. Whether it carries a fragment at
/// all is read off the `#` itself, so a bare trailing `#` counts, as in the
/// reference client.
///
/// Where it differs from the reference client's JS `URL`: Foundation's parser
/// escapes a raw `|`, `[`, `]`, a lone `%`, and in a query `^`, `\`, `` ` ``, `{`
/// and `}`, all of which a WHATWG parser keeps as written, so their raw and
/// escaped forms compare equal here, where in JS they differ.
func fragmentOf(_ url: String, path: String, qs: String) -> Bool {
    guard let hash = url.firstIndex(of: "#") else { return false }
    let ref = String(url[..<hash])
    if ref.isEmpty { return true }
    // Both sides escaped alike, so a raw `/café` and its `/caf%C3%A9` compare equal.
    let pageUrl = "http://page" + encodeKeepingEscapes(qs.isEmpty ? path : path + "?" + qs)
    guard let base = URL(string: pageUrl),
          let resolved = URL(string: encodeKeepingEscapes(ref), relativeTo: base)?.absoluteURL,
          let page = URLComponents(url: base.standardized, resolvingAgainstBaseURL: false),
          let comps = URLComponents(url: resolved, resolvingAgainstBaseURL: true)
    else { return false }
    func pathOf(_ c: URLComponents) -> String { c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath }
    return pathOf(comps) == pathOf(page) && comps.percentEncodedQuery == page.percentEncodedQuery
}

// Heartbeat (mirror assets/js/arizona-worker.js): ping "0" every 30s, pong "1";
// a pong still pending at the next tick means the socket is silently dead.
private let sysPing = "0"
private let sysPong = "1"
private let heartbeatMs = 30_000

/// Diagnostics sink. AzWire has no logging dependency (it must build on any
/// platform), so a skipped op or a lost frame is reported on stderr -- the
/// counterpart of Android's `Log.w` and the reference client's `console.warn`.
/// Stderr, not `print`: stdout is block-buffered when it is not a terminal, so
/// the lines of an app killed at the end of a UI test would never be written.
/// A variable so the logic tests can observe what was reported.
var azWarnSink: (String) -> Void = { message in
    FileHandle.standardError.write(Data("[arizona] \(message)\n".utf8))
}

func azWarn(_ message: String) {
    azWarnSink(message)
}

/// Connects to an Arizona server's WebSocket and renders its `?json` view.
///
/// Native has no SSR page, so we connect with `_az_reconnect=1` to make the live
/// process emit its `mount_and_render` output as the first `OP_REPLACE`. Incoming
/// ops mutate the `root` node tree in place; `onChange` fires so a UI layer can
/// re-render. The apply path (`handleText`/`dispatch`) is synchronous and
/// UI-agnostic, so it is unit-testable on any platform. Mirrors
/// e2e/utils/json_client.js and Android's `AzClient`.
public final class AzClient {
    /// The current root widget node; nil until the first frame arrives.
    public private(set) var root: Node?

    /// Connection state, for a placeholder UI.
    public private(set) var status: ConnStatus = .connecting

    /// Invoked on the main thread after any state change (a frame applied or the
    /// status changed), so a UI layer can re-render. AzWire stays UI-agnostic.
    public var onChange: (() -> Void)?

    private let wsBase: String
    // The reconnect URL: the page on screen. It moves only when a navigate's reply
    // arrives that put its page on screen (or a full navigate connects fresh), never
    // when a navigate is sent -- a reconnect after a lost navigate must re-mount
    // the view the client shows, not the one it asked for.
    private var wsUrl: String
    // The page on screen, the path and query as a navigate asked for them (as
    // written, the way the web client keeps `_shownPath`/`_shownQs`).
    private(set) var shownPath: String
    private(set) var shownQs: String

    private let cache = FingerprintCache()
    private lazy var interleaver = Interleaver(cache)

    // viewId -> (az -> node). Per-view so two instances of the same stateful child
    // (which share a fingerprint's az values) don't collide. Internal (not
    // private) so the logic tests can assert on it.
    var views: [String: [String: Node]] = [:]
    private var viewId: String?

    private let makeTransport: (URL) -> WebSocketTransport
    private let runOnMain: (@escaping () -> Void) -> Void
    private let runAfter: (Int, DispatchWorkItem) -> Void
    private var transport: WebSocketTransport?

    // Bumped on every connect and on every accepted close, and captured by value
    // in each socket's callbacks. A callback whose generation is stale belongs to
    // a socket we have already retired, so it is dropped -- see `handleClose`.
    private var generation = 0

    private var closing = false
    private var reconnectAttempt = 0
    /// When the open socket's view last mounted (an OP_REPLACE), in ms, or nil
    /// before it has: only a working session resets the backoff.
    private(set) var mountedAt: Int?
    private var heartbeatPending = false
    private var heartbeatItem: DispatchWorkItem?
    // The backoff-delayed reconnect, or the delayed fresh connection of a bounded
    // full navigate (see `navLoadDelay`).
    private var reconnectItem: DispatchWorkItem?

    /// The clock, in ms. A variable so the logic tests can move time.
    var clockMs: () -> Int = nowMs

    // Reconnect to the page on screen (mirrors the reference JSON client).
    // `live`: the socket has opened and not closed. `mountProof`: no mount yet on
    // this socket, so its first OP_REPLACE is the one that puts the page on
    // screen back. `ended`: a deliberate end (1000) stopped the reconnects.
    private var live = false
    private var mountProof = false
    private var ended = false

    /// A navigate frame sent on the open socket, owed its reply.
    struct OwedNav: Equatable {
        let path: String
        let qs: String
        /// The view had user input when it was issued (see `userActed`).
        let acted: Bool
    }

    /// The one navigation waiting for the page on screen to be live again.
    struct PendingNav: Equatable {
        let path: String
        let qs: String
        /// The connect attempts started when it was pended (see `dials`).
        let dials: Int
        /// Requeued from a reply a close lost, not issued while down.
        let lost: Bool
        let acted: Bool

        var target: String { qs.isEmpty ? path : path + "?" + qs }
    }

    // Connect attempts started so far, and whether the last one was scheduled at
    // the backoff's cap: a pending navigation records the count when pended, and
    // once an attempt started after it fails without opening, no socket is about
    // to carry it, so it connects fresh to its page -- one a close lost (`lost`)
    // only once an attempt at the cap fails, so a restart has time to come back.
    private var dials = 0
    private var dialCapped = false
    private var nextCapped = false

    // Reply refs: every navigate frame carries one, and the server answers it with
    // exactly one frame carrying it back as "r".
    private var nextRef = 1
    /// The navigates sent on the open socket, by ref.
    private(set) var navOwed: [Int: OwedNav] = [:]
    /// The navigation a down socket could not carry -- issued while down, or owed
    /// a reply a close lost -- sent once the reconnect's OP_REPLACE has put the
    /// page on screen back. The last one wins.
    private(set) var pendingNav: PendingNav?
    // The reply ref of the last navigate sent: the reply to an older one runs no
    // navigation it carries (newer wins).
    private var lastNavRef: Int?

    // While a server frame's effects run: what they send is no user input.
    private var inFrame = false
    /// A person acted on the view on screen since it mounted: the UI layer called
    /// `noteUserInput()` from a real touch or key handler (`tap` does). A bare app
    /// `navigate`/`pushEvent` is no person. Set to the issuing navigate's own
    /// `acted` when its reply mounts the view, cleared at any other mount. A
    /// navigate issued with no input since (one a view makes on connect) is what a
    /// loop is made of; one answering a person's input is theirs.
    private(set) var userActed = false
    // While the effects of the reply to a navigate issued with no input run.
    private var answeringNav = false
    /// The fresh connection of a bounded full navigate is waiting its delay: the
    /// client has no open socket for up to `navLoadFailsafeMs` meanwhile.
    private(set) var delayedReopen = false
    // The fresh connections answering navigates issued with no input.
    private var navLoads: [(t: Int, slow: Bool)] = []

    /// - Parameters:
    ///   - makeTransport: factory for the socket (a fresh one per connect, like
    ///     the Android client). Defaults to `URLSessionWebSocketTransport` on
    ///     Apple platforms; tests inject a mock.
    ///   - runOnMain: marshals transport callbacks onto the main thread. Tests
    ///     pass a synchronous closure.
    ///   - runAfter: schedules the backoff-delayed reconnect. Tests capture the
    ///     work item and run it by hand, so the reconnect path is exercised
    ///     without waiting out a real backoff.
    public init(
        baseUrl: String,
        path: String,
        makeTransport: ((URL) -> WebSocketTransport)? = nil,
        runOnMain: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
        runAfter: @escaping (Int, DispatchWorkItem) -> Void = { ms, item in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: item)
        }
    ) {
        let scheme: String
        if let r = baseUrl.range(of: "http") {
            scheme = baseUrl.replacingCharacters(in: r, with: "ws")
        } else {
            scheme = baseUrl
        }
        self.wsBase = scheme + "/ws"
        self.wsUrl = Self.reconnectUrl(wsBase: scheme + "/ws", target: path)
        let shown = splitTarget(path)
        self.shownPath = shown.path
        self.shownQs = shown.qs
        self.runOnMain = runOnMain
        self.runAfter = runAfter
        self.makeTransport = makeTransport ?? { url in
            #if canImport(Darwin)
            return URLSessionWebSocketTransport(url: url)
            #else
            preconditionFailure("no default transport on this platform; inject makeTransport")
            #endif
        }
    }

    public func connect() {
        closing = false
        reconnectItem?.cancel()
        reconnectItem = nil
        delayedReopen = false
        // Replacing a socket loses every reply it still owes (its close lands on a
        // stale generation below, so `handleClose` will not see it).
        loseOwedNavs()
        retireSocket()
        let gen = generation
        status = .connecting
        mountedAt = nil
        ended = false
        dials += 1
        dialCapped = nextCapped
        guard let url = URL(string: wsUrl) else { preconditionFailure("bad ws url: \(wsUrl)") }
        let transport = makeTransport(url)
        self.transport = transport
        transport.onOpen = { [weak self] in
            self?.runOnMain { self?.handleOpen(gen) }
        }
        transport.onText = { [weak self] text in
            self?.runOnMain { self?.handleFrame(text, gen) }
        }
        transport.onClose = { [weak self] code in
            self?.runOnMain { self?.handleClose(code, gen) }
        }
        transport.connect()
    }

    public func close() {
        closing = true
        stopHeartbeat()
        reconnectItem?.cancel()
        reconnectItem = nil
        delayedReopen = false
        // Nothing runs after close(): a navigation a down socket held back goes too.
        pendingNav = nil
        navOwed = [:]
        // Retired, so a frame the socket already queued is dropped rather than run
        // (a full navigate in it would open a new socket). The status is set here:
        // the retired socket's close is stale, and a bounded fresh connection
        // waiting its delay has no socket to report one.
        retireSocket()
        status = .disconnected
        onChange?()
    }

    // Retire the open socket *before* closing it, so its close notification lands
    // on a stale generation and does not reconnect. It still has to be closed: an
    // orphaned socket keeps its live process on the server and keeps pushing
    // frames the UI would apply. A deliberate end (1000), as the reference client
    // closes the socket it replaces.
    private func retireSocket() {
        stopHeartbeat()
        generation += 1
        live = false
        mountProof = false
        transport?.close(code: 1000)
        transport = nil
    }

    // A close loses every reply still owed, whatever happens next. The last
    // navigate owed one becomes the pending one, whatever the close: the server
    // answers a navigate it could not complete with a full navigate, so one still
    // owed is not one it failed (one whose reply this client lost may run again: a
    // navigation must be idempotent).
    private func loseOwedNavs() {
        if let ref = navOwed.keys.max(), let last = navOwed[ref] {
            pendingNav = PendingNav(path: last.path, qs: last.qs, dials: dials, lost: true, acted: last.acted)
        }
        navOwed = [:]
    }

    /// Abruptly drop the socket (like a network failure) to exercise reconnect.
    public func forceDrop() {
        transport?.cancel()
    }

    // MARK: - Socket callbacks (generation-guarded)

    private func handleOpen(_ gen: Int) {
        guard gen == generation, let transport else { return }
        live = true
        mountProof = true
        transport.send(cachedFpsFrame())
        startHeartbeat()
    }

    /// The `["cached_fps", [...]]` announcement: the fingerprints this client holds
    /// statics for, so the server can omit them from what it renders next (a
    /// reconnect mounts a fresh live process with an empty sent set, so without the
    /// announcement every reconnect re-ships every template's statics). Native
    /// deliberately does NOT pass `_az_fps_follow`: the server keeps the immediate
    /// resync, and this seeds the process for the frames after it.
    func cachedFpsFrame() -> String {
        JSONValue.array([.string("cached_fps"), .array(cache.announce().map { .string($0) })])
            .serialized
    }

    private func handleFrame(_ text: String, _ gen: Int) {
        guard gen == generation else { return }
        handleText(text)
    }

    /// Apply one received text frame. Synchronous and UI-agnostic (the unit of
    /// behavior the logic tests drive directly).
    func handleText(_ text: String) {
        heartbeatPending = false // any frame proves the socket is live
        if text == sysPong { return }
        // A frame that will not parse is the same class of problem as an op that
        // will not apply: it is the server's output, not the user's, and dropping it
        // must cost one frame rather than the app. `parse` TRAPS on bad JSON, so the
        // checked variant is what makes that possible here.
        guard let msg = try? JSONValue.parseChecked(text) else {
            azWarn("unparseable frame; skipping")
            return
        }
        let ops = msg["o"]?.arrayValue
        // An OP_REPLACE is a mount: the reconnect's first render, or a navigate's
        // new view.
        let mounted = ops?.contains(where: { $0.arrayValue?.first?.intValue == Op.replace }) ?? false
        let ref = msg["r"]?.intValue
        let nav = ref.flatMap { navOwed[$0] }
        if mounted {
            mountedAt = clockMs()
            // A navigate reply's mount keeps its navigate's input.
            userActed = nav?.acted == true
        }
        var effects = msg["e"]?.arrayValue
        if let ref, let nav {
            // Newer wins: the reply to an older navigate than the last one sent
            // runs no navigation it carries; its ops and other effects still apply.
            if ref != lastNavRef { effects = effects?.filter { !isNavigation($0) } }
            navOwed[ref] = nil
            // A navigate's reply that put its page on screen moves the reconnect
            // there; one that navigates again moves nothing.
            if !navigates(msg["e"]?.arrayValue, path: nav.path, qs: nav.qs) { dialPage(nav.path, nav.qs) }
        }
        if let ops { applyOps(ops) }
        status = .connected
        // Handler-returned effects: dispatch the portable ones, skip web-only.
        inFrame = true
        answeringNav = nav.map { !$0.acted } ?? false
        for eff in effects ?? [] { runEffect(eff.arrayValue ?? [], strict: false, target: nil) }
        inFrame = false
        answeringNav = false
        // The socket's first mount put the page on screen back: send the
        // navigation it could not carry.
        if mounted && mountProof {
            mountProof = false
            replayPendingNav()
        }
        onChange?()
    }

    /// A person acted: the UI layer calls this from a real touch or key handler
    /// (`tap` does), as the web client listens for trusted pointer and key events.
    /// It is what tells a person's navigate from a loop a view makes on connect.
    public func noteUserInput() {
        userActed = true
    }

    /// Fire the command read from a node's tap prop (e.g. `on_tap`), routing the
    /// event to the node's enclosing view (the root, or a stateful child).
    public func tap(_ node: Node, prop: String = "on_tap") {
        guard let cmds = node.props[prop]?.arrayValue else { return }
        // A tap is a person's touch.
        noteUserInput()
        for cmd in commands(cmds) { runEffect(cmd, strict: true, target: node.viewId) }
    }

    /// Send an event frame `[ViewId, Event, Payload]`. ViewId defaults to the
    /// root view; a tap routes to the tapped node's enclosing view.
    public func pushEvent(_ event: String, payload: JSONValue = .object([:]), target: String? = nil) {
        guard let vid = target ?? viewId else {
            azWarn("event \"\(event)\" dropped: no view mounted yet")
            return
        }
        send(JSONValue.array([.string(vid), .string(event), payload]).serialized)
    }

    // Nothing goes out before the socket has opened: a frame handed to a socket
    // that is still connecting has no reply coming if the handshake fails, so it
    // is reported as dropped, like one with no socket at all.
    private func send(_ frame: String) {
        guard live, let transport else { return azWarn("frame dropped: no socket: \(frame)") }
        transport.send(frame)
    }

    /// SPA navigate: transition to a new view on the same socket (the server's
    /// handle_navigate re-mounts and replies with OP_REPLACE). Mirrors the browser
    /// sending `["navigate", {path, qs}, ref]`. While the socket is down it is not
    /// sent: it becomes the pending navigation (the last one wins), sent once the
    /// reconnect has put the page on screen back -- once a page has mounted and no
    /// deliberate end (1000) stopped the reconnects: otherwise nothing proves a
    /// socket will open again, so it connects fresh to its page. After `close()`
    /// nothing runs.
    public func navigate(_ path: String) {
        // A person navigating does not wait out a bounded fresh connection, nor land
        // on the page it was for: it connects fresh to their page at once.
        if !inFrame && userActed && delayedReopen {
            reload(path)
            return
        }
        navigate(path, acted: userActed)
    }

    // `acted`: the view had user input when it was issued (see `userActed`).
    private func navigate(_ path: String, acted: Bool) {
        if closing { return }
        let (p, qs) = splitTarget(path)
        if !live && (root == nil || ended) {
            reload(path)
            return
        }
        if !live {
            // One to the page on screen leaves nothing to carry: drop the pending one.
            pendingNav = isShown(p, qs) ? nil : PendingNav(path: p, qs: qs, dials: dials, lost: false, acted: acted)
            return
        }
        let ref = nextRef
        nextRef += 1
        send(JSONValue.array([
            .string("navigate"), .object(["path": .string(p), "qs": .string(qs)]), .int(ref),
        ]).serialized)
        // It went out on the open socket: it is owed a reply, and it supersedes
        // the pending one.
        lastNavRef = ref
        pendingNav = nil
        navOwed[ref] = OwedNav(path: p, qs: qs, acted: acted)
    }

    // Send the pending navigation, unless it names the page on screen -- the one
    // the reconnect just mounted.
    private func replayPendingNav() {
        guard let pending = pendingNav else { return }
        pendingNav = nil
        if isShown(pending.path, pending.qs) { return }
        navigate(pending.target, acted: pending.acted)
    }

    private func isShown(_ path: String, _ qs: String) -> Bool {
        path == shownPath && qs == shownQs
    }

    // Point the reconnect at the page on screen.
    private func dialPage(_ path: String, _ qs: String) {
        shownPath = path
        shownQs = qs
        wsUrl = Self.reconnectUrl(wsBase: wsBase, target: qs.isEmpty ? path : path + "?" + qs)
    }

    // Record a fresh connection answering a navigate issued with no input, and
    // return how long it must wait: 0 within the bound, `navLoadFailsafeMs` past it.
    // Internal so the logic tests can drive the clock through it.
    func navLoadDelay() -> Int {
        let now = clockMs()
        let recent = navLoads.filter { now - $0.t < navLoadWindowMs }
        let last = recent.max { $0.t < $1.t }
        let slow = recent.count >= navLoadMax || (last.map { $0.slow && now - $0.t < navLoadQuietMs } ?? false)
        let delay = slow ? navLoadFailsafeMs : 0
        navLoads = recent + [(t: now + delay, slow: slow)]
        if slow && !(last?.slow ?? false) {
            azWarn("navigations with no user input keep connecting fresh; each now waits \(navLoadFailsafeMs) ms")
        }
        return delay
    }

    /// A `full` navigate: the server cannot serve `path` on this socket (a
    /// middleware halt, different layouts, no live route). Sending the navigate
    /// back would loop, so do what a browser's full page load does: drop this
    /// socket and connect fresh to the path, running its upgrade middlewares and
    /// mount anew. A refused upgrade then takes the normal backoff. One answering
    /// a navigate issued with no input is bounded (`navLoadDelay`).
    func reload(_ path: String) {
        // After close() nothing runs: a full navigate a tap still fires opens nothing.
        if closing { return }
        let (p, qs) = splitTarget(path)
        dialPage(p, qs)
        // A fresh page: nothing the old one owed or held back carries over.
        navOwed = [:]
        pendingNav = nil
        let delay = answeringNav ? navLoadDelay() : 0
        if delay == 0 {
            connect()
            return
        }
        reconnectItem?.cancel()
        retireSocket()
        status = .connecting
        delayedReopen = true
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.closing else { return }
            self.connect()
        }
        reconnectItem = item
        runAfter(delay, item)
    }

    /// The socket URL for `target` (a path, optionally with a query), the way the
    /// browser connect carries it: the route in `_az_path`, the query as plain params.
    /// The query is kept as written, so it is re-encoded pair by pair (as the
    /// reference client's `URLSearchParams` does): appended raw, a character a URL
    /// cannot hold (`q=a b`, a `#`) makes `URL(string:)` re-encode the whole string,
    /// `_az_path` included, or fail outright. The framework keys come first: the
    /// server reads a key's first value, so a page query carrying `_az_reconnect`
    /// or `_az_path` cannot override them.
    static func reconnectUrl(wsBase: String, target: String) -> String {
        let (path, qs) = splitTarget(target)
        var url = wsBase + "?_az_reconnect=1&_az_path=" + encodeURIComponent(path)
        for pair in qs.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let value = kv.count > 1 ? kv[1] : ""
            url += "&" + encodeURIComponent(formDecode(kv[0])) + "=" + encodeURIComponent(formDecode(value))
        }
        return url
    }

    // MARK: - Op application

    private func applyOps(_ ops: [JSONValue]) {
        // Top-level ops address nodes as "ViewId:az" via the per-view registry;
        // OP_REMOVE_NODE searches the whole tree to splice the node out.
        let scope = viewScope()
        for op in ops { dispatch(op, scopeRoot: root, scope: scope) }
    }

    /// How one op batch addresses and re-indexes nodes: `resolve` maps an op
    /// target to a node (nil when unknown), and `unindexChildren`/`reindex` keep
    /// the registry in step with the tree whenever an op discards a node's children
    /// or grafts a new subtree on. Three exist -- the top-level one ("ViewId:az"
    /// over the per-view registry), the per-item one in `applyInner`, and the
    /// child-view one in `applyChildViewOps`.
    struct Scope {
        let resolve: (String) -> Node?
        let unindexSubtree: (Node) -> Void
        let unindexChildren: (Node) -> Void
        let reindex: (Node) -> Void
    }

    private func viewScope() -> Scope {
        Scope(
            resolve: { [unowned self] target in self.resolve(target) },
            unindexSubtree: { [unowned self] node in self.unindexInViews(node) },
            unindexChildren: { [unowned self] node in self.unindexChildrenInViews(node) },
            reindex: { [unowned self] node in self.reindexInViews(node) }
        )
    }

    private func unindexInViews(_ node: Node) {
        unindexByViews(node, &views)
    }

    private func unindexChildrenInViews(_ node: Node) {
        for child in node.children {
            if case let .node(n) = child { unindexByViews(n, &views) }
        }
    }

    private func reindexInViews(_ node: Node) {
        indexByViews(node, &views)
    }

    // Apply one op through `scope`. Top-level ops pass "ViewId:az"; an
    // OP_ITEM_PATCH's inner ops pass a bare az resolved within the patched item.
    // `scopeRoot` bounds OP_REMOVE_NODE's search.
    //
    // Each op is isolated: an unexpected wire shape (or a target this client
    // cannot resolve) must degrade one slot, not take the app down. Mirrors the
    // browser client's per-op try/catch in applyOps -- which is why the wire
    // helpers on this path throw `WireError` instead of calling
    // `preconditionFailure` (a trap is not catchable).
    func dispatch(_ op: JSONValue, scopeRoot: Node?, scope: Scope) {
        do {
            try dispatchOne(op.arrayValue ?? [], scopeRoot: scopeRoot, scope: scope)
        } catch {
            azWarn("op \(op.serialized) failed; skipping: \(error)")
        }
    }

    // Positional operand access that reports a short op as a recoverable wire
    // error instead of trapping on the array bound.
    private func operand(_ a: [JSONValue], _ i: Int) throws -> JSONValue {
        guard i < a.count else { throw WireError.malformed("op \(a) has no operand \(i)") }
        return a[i]
    }

    private func text(_ a: [JSONValue], _ i: Int) throws -> String {
        guard let s = try operand(a, i).stringValue else {
            throw WireError.malformed("op \(a) operand \(i) is not a string")
        }
        return s
    }

    private func dispatchOne(_ a: [JSONValue], scopeRoot: Node?, scope: Scope) throws {
        guard a.count >= 2 else { throw WireError.malformed("op too short: \(a)") }
        // A child view's ops ride in a `[ChildViewId, ChildOps]` wrapper that
        // `flatten_ops/2` unwraps only at TOP level -- so a ?stateful child inside
        // a stream item ships the wrapper as an OP_ITEM_PATCH INNER op, whose first
        // element is a view-id string rather than an op code.
        guard let code = a[0].intValue else {
            guard let childViewId = a[0].stringValue else {
                throw WireError.malformed("op head is neither an op code nor a view id: \(a[0])")
            }
            applyChildViewOps(childViewId, a[1].arrayValue ?? [], scopeRoot: scopeRoot)
            return
        }
        if code == Op.replace {
            // The live view id is the rendered root's `id` (== the server's
            // socket.view_id, what it prefixes pushed ops with), NOT a[1] -- after
            // a navigate a[1] is the OLD id (the replace target).
            let raw = try operand(a, 2)
            let json = try interleaver.interleave(raw)
            // Build BEFORE committing: a malformed payload must leave the previous
            // tree and registry intact, not half-cleared.
            let node = try buildTree(json, view: json["id"]?.stringValue)
            viewId = node.viewId
            views = [:]
            indexByViews(node, &views)
            root = node
            return
        }
        let target = try text(a, 1)
        guard let node = scope.resolve(target) else {
            // Loud like the browser client's missing-target warn: a silently
            // dropped op reads as "nothing happened" and costs a debugging trip.
            azWarn("op \(code) target \"\(target)\" not found; skipping")
            return
        }
        switch code {
        case Op.text:
            // OP_TEXT is usually a scalar, but a nested-template dynamic (e.g. a
            // conditional subtree) ships a {f,s,d} payload, and a container full
            // render (a plain-list or stream `?each`) re-renders a node's content
            // wholesale. Either way the children are REPLACED, so the registry has
            // to follow: drop the destroyed subtree's entries and index the new
            // one, or every az the payload introduced -- a nested child view's id
            // included -- is unaddressable.
            let raw = try operand(a, 2)
            let payload = try interleaver.decode(raw)
            scope.unindexChildren(node)
            node.children = []
            try addChild(node, payload, node.viewId)
            scope.reindex(node)
        case Op.removeNode:
            // A dynamic returned the `remove` sentinel: drop the node from its
            // parent. One-way -- bringing it back needs a parent re-render.
            //
            // Unindex only on a successful splice: the registry must not lose a node
            // that is still in the tree.
            if removeFromParent(scopeRoot, node) { scope.unindexSubtree(node) }
        case Op.setAttr:
            let name = try text(a, 2)
            node.props[name] = try operand(a, 3)
        case Op.remAttr:
            let name = try text(a, 2)
            node.props[name] = nil
        case Op.insert:
            let posValue = try operand(a, 3)
            guard let pos = posValue.intValue else {
                throw WireError.malformed("insert position is not an int: \(a)")
            }
            let raw = try operand(a, 4)
            let payload = try interleaver.decode(raw)
            // `enclosingView`, not the container's view outright: an item that is
            // itself a view root owns its subtree under its own id.
            let item = try buildTree(payload, view: enclosingView(payload, node.viewId))
            // Any out-of-range position appends (the server's tail insert is -1).
            // Spelled as a range test, not `== -1`: a raw negative index TRAPS
            // `Array.insert` here, so the guard is load-bearing, not just parity.
            if pos < 0 || pos >= node.children.count {
                node.children.append(.node(item))
            } else {
                node.children.insert(.node(item), at: pos)
            }
            // Index the new item, like OP_REPLACE already indexes the items it
            // renders: a ?stateful child inside a stream item owns its own view id,
            // and that view's ops arrive addressed to it.
            scope.reindex(item)
        case Op.remove:
            let key = try text(a, 2)
            if let i = indexOfKey(node, key) {
                // Drop the item's entries: since OP_INSERT indexes what it grafts in,
                // not unindexing here would grow the registry -- and pin the detached
                // subtree -- once per insert/remove cycle for the life of the
                // connection.
                if case let .node(item) = node.children[i] { scope.unindexSubtree(item) }
                node.children.remove(at: i)
            }
        case Op.move:
            let key = try text(a, 2)
            guard let i = indexOfKey(node, key) else { return }
            let item = node.children.remove(at: i)
            let afterKey = try operand(a, 3)
            if case .null = afterKey {
                node.children.insert(item, at: 0)
            } else if let after = afterKey.stringValue, let r = indexOfKey(node, after) {
                node.children.insert(item, at: r + 1)
            } else {
                node.children.append(item)
            }
        case Op.itemPatch:
            let key = try text(a, 2)
            let inner = try operand(a, 3).arrayValue ?? []
            if let i = indexOfKey(node, key), case let .node(item) = node.children[i] {
                applyInner(item, inner)
            }
        default:
            azWarn("unhandled op code \(code); skipping")
        }
    }

    // Apply an OP_ITEM_PATCH's inner ops, scoped to one keyed item: inner ops
    // carry bare az indices resolved within the item's own subtree.
    //
    // Addressing is item-local, but index MAINTENANCE is both: an inner op that
    // rebuilds a subtree can introduce a nested `az_view` -- a `?stateful` child a
    // conditional in the item template just switched on -- and that child's own ops
    // arrive as TOP-LEVEL "ChildViewId:az" targets. Keeping them out of the
    // per-view registry leaves the child unaddressable and its slot frozen.
    private func applyInner(_ item: Node, _ innerOps: [JSONValue]) {
        var local: [String: Node] = [:]
        indexByAz(item, &local)
        let scope = Scope(
            resolve: { az in local[az] ?? item },
            unindexSubtree: { [unowned self] node in
                unindexByAz(node, &local)
                self.unindexInViews(node)
            },
            unindexChildren: { [unowned self] node in
                for child in node.children {
                    if case let .node(n) = child { unindexByAz(n, &local) }
                }
                self.unindexChildrenInViews(node)
            },
            reindex: { [unowned self] node in
                indexByAz(node, &local)
                self.reindexInViews(node)
            }
        )
        for op in innerOps { dispatch(op, scopeRoot: item, scope: scope) }
    }

    // Apply a child view's ops (the `[ChildViewId, ChildOps]` wrapper): their
    // targets are bare `az`s resolved inside that child's own registry, exactly as
    // the top-level flattened "ChildViewId:az" form resolves. `scopeRoot` stays the
    // enclosing item so OP_REMOVE_NODE's parent search still finds the node.
    private func applyChildViewOps(_ childViewId: String, _ childOps: [JSONValue], scopeRoot: Node?) {
        let scope = Scope(
            resolve: { [unowned self] az in self.views[childViewId]?[az] },
            unindexSubtree: { [unowned self] node in self.unindexInViews(node) },
            unindexChildren: { [unowned self] node in self.unindexChildrenInViews(node) },
            reindex: { [unowned self] node in self.reindexInViews(node) }
        )
        for op in childOps { dispatch(op, scopeRoot: scopeRoot, scope: scope) }
    }

    // Find `target` within `parent`'s subtree and remove it from its parent's
    // children. Used by OP_REMOVE_NODE.
    @discardableResult
    private func removeFromParent(_ parent: Node?, _ target: Node) -> Bool {
        guard let parent else { return false }
        if let i = parent.children.firstIndex(where: { if case let .node(n) = $0 { return n === target }; return false }) {
            parent.children.remove(at: i)
            return true
        }
        for child in parent.children {
            if case let .node(n) = child, removeFromParent(n, target) { return true }
        }
        return false
    }

    // Index of the keyed child (by its `az_key` prop) in a stream container, or nil.
    private func indexOfKey(_ container: Node, _ key: String) -> Int? {
        container.children.firstIndex {
            if case let .node(n) = $0 { return n.props["az_key"]?.stringValue == key }
            return false
        }
    }

    // Resolve a top-level op's "ViewId:az" target within that view's own registry.
    // Nil when unknown (or unscoped) -- the caller warns and skips the op.
    private func resolve(_ target: String) -> Node? {
        guard let (viewId, az) = splitOpTarget(target) else { return nil }
        return views[viewId]?[az]
    }

    // Run one effect command (a tap prop or a server "e" entry). `strict` traps on
    // an unsupported command (taps); non-strict skips it (web-only effects don't
    // apply to native). `target` (a tap's enclosing view id) routes the event.
    private func runEffect(_ cmd: [JSONValue], strict: Bool, target: String?) {
        guard let code = cmd.first?.intValue else {
            if strict { assertionFailure("bad command: \(cmd)") }
            return
        }
        switch code {
        case Effect.pushEvent:
            guard let name = effectArg(cmd) else { return }
            pushEvent(name, payload: cmd.count > 2 ? cmd[2] : .object([:]), target: target)
        case Effect.navigate:
            guard let path = effectArg(cmd) else { return }
            let full = cmd.count > 2 && cmd[2]["full"]?.boolValue == true
            // A fragment of the page on screen has nothing to ask the server.
            if !full && fragmentOf(path, path: shownPath, qs: shownQs) { return }
            if full { reload(path) } else { navigate(path) }
        default: if strict { assertionFailure("unsupported command: \(cmd)") }
        }
    }

    // Both portable commands carry their event name / path at index 1. A command
    // missing it is malformed wire input, not an unsupported effect: warn and skip.
    // The server's "e" entries arrive asynchronously, and a bare `cmd[1]` subscript
    // (or a `stringValue!`) would TRAP the app over one bad command -- the Kotlin
    // client raises there and its per-effect catch handles it; Swift cannot catch,
    // so the check has to happen before the access.
    private func effectArg(_ cmd: [JSONValue]) -> String? {
        guard cmd.count > 1, let arg = cmd[1].stringValue else {
            azWarn("malformed command \(cmd); skipping")
            return nil
        }
        return arg
    }

    // MARK: - Reconnect & heartbeat (main-thread timers; only armed once connected)

    // Flip to DISCONNECTED and, unless we closed on purpose or it was a normal
    // close (1000), reopen with backoff -- re-mounting the page on screen via
    // _az_reconnect=1.
    //
    // Exactly one close is honored per socket: accepting it bumps the generation,
    // so any further notification carrying `gen` is dropped. A transport is free
    // to report the same drop more than once -- `URLSessionWebSocketTask` reports
    // it through both the failed `receive` and the delegate's `didCloseWith`, and
    // the two can arrive seconds apart -- and the second report would otherwise
    // open a *second* socket. Two sockets means two live processes: the later
    // mount replaces the rendered tree from scratch, silently discarding the
    // state the user just produced on the first one. The same guard drops a late
    // close from a socket already superseded by `connect()`, which would
    // otherwise flip a healthy connection to DISCONNECTED.
    private func handleClose(_ code: Int, _ gen: Int) {
        guard gen == generation else { return }
        generation += 1
        // An attempt that never opened.
        let failedAttempt = !live
        live = false
        mountProof = false
        transport = nil
        stopHeartbeat()
        status = .disconnected
        loseOwedNavs()
        onChange?()
        if code == 1000 {
            // No reconnect follows a deliberate end: a pending navigation connects
            // fresh to its page, and a later navigate does too (see `navigate`).
            if let pending = pendingNav {
                pendingNav = nil
                reload(pending.target)
            } else {
                ended = true
            }
            return
        }
        // An attempt started after the navigation was pended failed without
        // opening: no socket is about to carry it, so it connects fresh to its page
        // (one a close lost only once an attempt at the backoff's cap fails, so an
        // ordinary restart has the whole backoff to come back).
        if failedAttempt, let pending = pendingNav, dials > pending.dials, !pending.lost || dialCapped {
            reload(pending.target)
            return
        }
        if resetsBackoff(code: code, mountedAt: mountedAt, now: clockMs()) { reconnectAttempt = 0 }
        nextCapped = reconnectAttempt >= backoffCapAttempt
        let delay = backoffDelayMs(reconnectAttempt)
        reconnectAttempt += 1
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.closing else { return }
            self.connect()
        }
        reconnectItem = item
        runAfter(delay, item)
    }

    private func startHeartbeat() {
        heartbeatItem?.cancel()
        heartbeatPending = false
        scheduleHeartbeat()
    }

    private func scheduleHeartbeat() {
        let item = DispatchWorkItem { [weak self] in self?.heartbeatTick() }
        heartbeatItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(heartbeatMs), execute: item)
    }

    private func heartbeatTick() {
        guard let transport else { return }
        if heartbeatPending {
            transport.cancel() // missed pong -> drop -> reconnect via onClose
            return
        }
        heartbeatPending = true
        transport.send(sysPing)
        scheduleHeartbeat()
    }

    private func stopHeartbeat() {
        heartbeatItem?.cancel()
        heartbeatItem = nil
        heartbeatPending = false
    }

    // encodeURIComponent semantics (matches the JS reference client / Android's
    // URLEncoder): percent-encode everything but the unreserved set.
    private static func encodeURIComponent(_ s: String) -> String {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

/// Decode one form-urlencoded key or value the way `URLSearchParams` does: `+` is
/// a space, a `%` and two hex digits a byte, any other `%` itself (`100%` stays),
/// and bytes that are not UTF-8 read as U+FFFD.
func formDecode(_ s: Substring) -> String {
    let u = Array(s.utf8)
    var bytes: [UInt8] = []
    var i = 0
    while i < u.count {
        if u[i] == UInt8(ascii: "+") {
            bytes.append(0x20)
            i += 1
        } else if u[i] == UInt8(ascii: "%"), i + 2 < u.count, let hi = hexValue(u[i + 1]), let lo = hexValue(u[i + 2]) {
            bytes.append(hi << 4 | lo)
            i += 3
        } else {
            bytes.append(u[i])
            i += 1
        }
    }
    return String(decoding: bytes, as: UTF8.self)
}

private func hexValue(_ b: UInt8) -> UInt8? {
    switch b {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): return b - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): return b - UInt8(ascii: "a") + 10
    case UInt8(ascii: "A")...UInt8(ascii: "F"): return b - UInt8(ascii: "A") + 10
    default: return nil
    }
}

/// Percent-encode a page or reference as a WHATWG URL parser does an http URL,
/// keeping an existing `%XX` escape, so a path or query written with raw
/// characters (`/café`, `q=a b`, `q='`) parses, and compares as its escaped form
/// does. Tab, CR and LF are dropped and a `\` in the path reads as `/`, as that
/// parser does.
func encodeKeepingEscapes(_ s: String) -> String {
    let u = Array(s.utf8).filter { !strippedChars.contains($0) }
    var out = ""
    var inQuery = false
    var i = 0
    while i < u.count {
        let b = u[i]
        if b == UInt8(ascii: "?"), !inQuery {
            inQuery = true
            out += "?"
        } else if b == UInt8(ascii: "\\"), !inQuery {
            out += "/"
        } else if b == UInt8(ascii: "%"), i + 2 < u.count, hexValue(u[i + 1]) != nil, hexValue(u[i + 2]) != nil {
            out += "%"
        } else if b < 0x20 || b > 0x7E || (inQuery ? queryEscaped : pathEscaped).contains(b) {
            out += String(format: "%%%02X", b)
        } else {
            out.unicodeScalars.append(Unicode.Scalar(b))
        }
        i += 1
    }
    return out
}

// The WHATWG path and (special) query percent-encode sets, beside the C0
// controls and non-ASCII bytes every set holds.
private let pathEscaped = Set(##" "#<>?^`{}"##.utf8)
private let queryEscaped = Set(##" "#<>'"##.utf8)
// Removed from anywhere in a URL by a WHATWG parser.
private let strippedChars = Set("\t\r\n".utf8)

/// A command value holds one command (`[0, "inc"]`) or a list of them
/// (`[[0, "inc"], [10, "/n"]]`), told apart by the first element exactly as the
/// web client's executeJS does: a command opens with its op code, a list with a
/// command.
func commands(_ cmds: [JSONValue]) -> [[JSONValue]] {
    if case .array = cmds.first { return cmds.map { $0.arrayValue ?? [] } }
    return [cmds]
}

/// The view id and the az of a "ViewId:az" target, nil when it is unscoped. Split at the
/// last `:`: a view id is the app's and may hold one, an az of the JSON target never does.
func splitOpTarget(_ target: String) -> (viewId: String, az: String)? {
    guard let colon = target.lastIndex(of: ":") else { return nil }
    return (String(target[..<colon]), String(target[target.index(after: colon)...]))
}
