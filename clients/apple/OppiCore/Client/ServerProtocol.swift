/// The Oppi HTTP protocol this app speaks. The server advertises its own
/// version in `/health` as `protocol` and in every response's
/// `X-Oppi-Protocol` header (`server/src/http-request-gate.ts`).
enum OppiServerProtocol {
    /// The oldest server protocol this app speaks. A newer server reports a
    /// higher number, which this app also speaks; an older one is refused.
    static let minimumServerVersion = 2
}
