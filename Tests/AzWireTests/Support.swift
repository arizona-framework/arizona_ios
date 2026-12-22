import Foundation
@testable import AzWire

/// In-memory transport for the logic tests: records sent frames and lets a test
/// drive `onOpen`/`onText`/`onClose` synchronously.
final class MockTransport: WebSocketTransport {
    var onOpen: (() -> Void)?
    var onText: ((String) -> Void)?
    var onClose: ((Int) -> Void)?
    private(set) var sent: [String] = []
    /// The code the client closed this socket with (1006 for a `cancel`), nil while
    /// open -- the assertion that a replaced socket is actually closed rather than
    /// left open and orphaned.
    private(set) var closedWith: Int?

    func connect() {}
    func send(_ text: String) { sent.append(text) }

    func close(code: Int) {
        closedWith = code
        onClose?(code)
    }

    func cancel() {
        closedWith = 1006
        onClose?(1006)
    }

    func simulateOpen() { onOpen?() }
    func simulateText(_ text: String) { onText?(text) }
    /// Report a close. A real transport may report the same drop twice (see
    /// `AzClient.handleClose`), so tests call this more than once on purpose.
    func simulateClose(_ code: Int = 1006) { onClose?(code) }
}

/// Concatenate a node's text descendants (through `#slot`s and elements).
func flatText(_ node: Node) -> String {
    var out = ""
    for child in node.children {
        switch child {
        case let .text(s): out += s
        case let .node(n): out += flatText(n)
        }
    }
    return out
}

/// A node's element (non-text) children.
func childNodes(_ node: Node) -> [Node] {
    node.children.compactMap { if case let .node(n) = $0 { return n }; return nil }
}
