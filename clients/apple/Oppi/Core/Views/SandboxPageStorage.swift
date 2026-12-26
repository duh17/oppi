import WebKit

/// What a hosted page loses with an origin of its own (`SandboxWebHost.hostedDocumentContentSecurityPolicy`) and pages use
/// without a second thought:
///
/// - `localStorage` and `sessionStorage`, whose very names throw then. They get ones that live as long as the web view, as
///   before: this keeps what the page stores, across reloads and the folder's pages, and only in memory.
/// - Its own pictures in a canvas or a WebGL texture. They are another origin's now, and allowed ones once the page asks
///   for them that way. So are the words of an error in a script file of its own. `SandboxWebHTMLRewriter` asks for what
///   stands in a page's markup.
/// - `history.pushState` to another path, which throws then. It keeps the state and leaves the address as it is.
@MainActor
final class PageStorage: NSObject, WKScriptMessageHandler {
    private static let world = WKContentWorld.world(name: "oppi-page-storage")
    private static let handler = "pageStorage"
    /// Characters each of the two may hold.
    private static let limit = 5 * 1024 * 1024
    /// Both at their limit, as JSON of the widest characters.
    private static let maxBytes = 12 * limit

    /// What the page last stored, as `[localStorage, sessionStorage]`, each a list of key and value. A new document asks
    /// for it as it starts, and `SandboxWebSchemeHandler` answers: what the old one stored as it went away is here by then.
    private(set) var kept = Data("[[],[]]".utf8)

    static func install(in controller: WKUserContentController) -> PageStorage {
        let storage = PageStorage()
        controller.add(storage, contentWorld: world, name: handler)
        controller.addUserScript(WKUserScript(source: pageScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        controller.addUserScript(WKUserScript(source: """
        addEventListener("oppi-page-storage", (event) => {
          if (typeof event.detail === "string") webkit.messageHandlers.\(handler).postMessage(event.detail);
        });
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
        return storage
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? String, body.utf8.count <= Self.maxBytes else { return }
        kept = Data(body.utf8)
    }

    private static let pageScript = """
    (() => {
      if (self.origin !== "null") return;
      let before = [[], []];
      try {
        const request = new XMLHttpRequest();
        request.open("GET", new URL("/oppi/storage", location.href).href, false);
        request.send();
        if (request.status === 200) before = JSON.parse(request.responseText);
      } catch {}
      let stores = [], isTold = false;
      const tell = () => {
        if (isTold) return;
        isTold = true;
        queueMicrotask(() => {
          isTold = false;
          dispatchEvent(new CustomEvent("oppi-page-storage", { detail: JSON.stringify(stores.map((kept) => [...kept])) }));
        });
      };
      const put = (kept, key, value) => {
        let size = key.length + value.length;
        for (const [name, text] of kept) if (name !== key) size += name.length + text.length;
        if (size > \(limit)) throw new DOMException("The quota has been exceeded.", "QuotaExceededError");
        kept.set(key, value);
        tell();
      };
      const makeStorage = (kept) => {
        const ways = Object.assign(Object.create(null), {
          getItem: (key) => kept.get(String(key)) ?? null,
          setItem: (key, value) => put(kept, String(key), String(value)),
          removeItem: (key) => { if (kept.delete(String(key))) tell(); },
          clear: () => { kept.clear(); tell(); },
          key: (index) => [...kept.keys()][index] ?? null,
        });
        return new Proxy(ways, {
          get: (_, key) => key === "length" ? kept.size : ways[key] ?? kept.get(key),
          set: (_, key, value) => { put(kept, String(key), String(value)); return true; },
          has: (_, key) => key === "length" || key in ways || kept.has(key),
          deleteProperty: (_, key) => { if (kept.delete(key)) tell(); return true; },
          ownKeys: () => [...new Set([...kept.keys(), ...Reflect.ownKeys(ways)])],
          getOwnPropertyDescriptor: (_, key) => kept.has(key)
            ? { value: kept.get(key), writable: true, enumerable: true, configurable: true }
            : key in ways ? { value: ways[key], writable: true, enumerable: false, configurable: true } : undefined,
        });
      };
      stores = ["localStorage", "sessionStorage"].map((name, index) => {
        const kept = new Map(before[index]);
        try { Object.defineProperty(window, name, { value: makeStorage(kept), configurable: true }); } catch {}
        return kept;
      });

      for (const name of ["pushState", "replaceState"]) {
        const original = History.prototype[name];
        History.prototype[name] = function (state, title, address) {
          try { return original.call(this, state, title, address); } catch (error) {
            if (error?.name !== "SecurityError") throw error;
            return original.call(this, state, title);
          }
        };
      }

      const asks = (element) => { if (!element.hasAttribute("crossorigin")) element.crossOrigin = "anonymous"; };
      for (const type of [HTMLImageElement, HTMLMediaElement, HTMLScriptElement]) {
        const source = Object.getOwnPropertyDescriptor(type.prototype, "src");
        Object.defineProperty(type.prototype, "src", { ...source, set(value) { asks(this); source.set.call(this, value); } });
      }
      new MutationObserver((changes) => {
        for (const change of changes) for (const node of change.addedNodes) {
          if (node instanceof HTMLImageElement || node instanceof HTMLMediaElement) asks(node);
          else if (node.firstElementChild) node.querySelectorAll("img,video,audio").forEach(asks);
        }
      }).observe(document, { childList: true, subtree: true });
    })();
    """
}
