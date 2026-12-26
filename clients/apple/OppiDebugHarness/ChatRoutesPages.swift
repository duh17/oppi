#if DEBUG
import UIKit

/// `CHAT_ROUTES_PAGES=<n>`: the chat ends in n replies that each embed a page, the kinds below in
/// turn, with plain replies between; `/files/current` serves them. `CHAT_ROUTES_PAGES_ONLY=<kind>`
/// embeds that one alone.
enum ChatRoutesPages {
    private static let environment = ProcessInfo.processInfo.environment
    static let isOn = environment["CHAT_ROUTES_PAGES"] != nil

    /// In the order they come up.
    static let kinds = ["planner", "ripening", "scene", "guide", "keeps-touches", "removed"]

    static func events(_ event: (_ id: String, _ text: String) -> TraceEvent) -> [TraceEvent] {
        guard let count = environment["CHAT_ROUTES_PAGES"].flatMap(Int.init) else { return [] }
        let kinds = environment["CHAT_ROUTES_PAGES_ONLY"].map { [$0] } ?? kinds
        return (0 ..< count).flatMap { index in
            let kind = kinds[index % kinds.count]
            // The embed is its own literal: a newline escape followed by a bang trips the no-force-unwrap rule.
            let embed = "!" + "[[pages/\(kind).html|\(title(kind))]]"
            return [
                event("chat-routes-page-\(index)", "PAGE_\(index) Here it is, ready to use:\n\n" + embed + "\n\nTell me what to change."),
                event("chat-routes-between-\(index)", "BETWEEN_\(index) The beds by the south wall get the most sun, so tomatoes and peppers go there. Beans can climb the fence. Leave a path wide enough for the barrow."),
            ]
        }
    }

    private static func title(_ kind: String) -> String {
        ["planner": "Garden planner", "ripening": "Ripening", "scene": "Falling leaves", "guide": "Field guide",
         "keeps-touches": "Drawing pad", "removed": "Old plan"][kind] ?? kind
    }

    /// The page or a file beside it that `query` names, nil for any other file and one that isn't there.
    static func file(_ query: String?) -> (body: Data, type: String)? {
        guard isOn, let query else { return nil }
        if query.contains("beds.json") { return (Data(#"[["Tomatoes",6],["Beans",4],["Peppers",3]]"#.utf8), "application/json") }
        return pages.first { query.contains("\($0.key).html") }.map { (Data($0.value.utf8), "text/html") }
    }

    static func isPage(_ query: String?) -> Bool { isOn && query?.contains("pages") == true }

    private static let head = """
    <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width"><style>
    :root{color-scheme:light dark;font:16px/1.45 -apple-system,system-ui}body{margin:0;padding:16px}h2{margin:0 0 10px;font-size:19px}
    button,input{font:inherit}.b{border:0;border-radius:10px;padding:9px 14px;background:#2f7d4f;color:#fff}
    li{padding:6px 0}ul{list-style:none;padding:0;margin:0 0 12px}</style>
    """

    private static let pages: [String: String] = [
        "planner": head + """
        <h2>What to plant</h2><ul id="list"></ul>
        <form id="add" style="display:flex;gap:8px"><input id="bed" placeholder="Another bed" aria-label="Another bed" style="flex:1;min-width:0;border:1px solid #8886;border-radius:10px;padding:8px;background:Field;color:FieldText"><button class="b">Add</button></form>
        <p id="sum" style="margin:12px 0 0;opacity:.7"></p>
        <script>
        const beds = new Map();
        const draw = () => { list.replaceChildren(...[...beds].map(([name, n]) => { const li = document.createElement("li"); li.style.cssText = "display:flex;align-items:center;gap:10px"; const b = Object.assign(document.createElement("button"), { textContent: "+", className: "b", ariaLabel: "More " + name, onclick: () => { beds.set(name, n + 1); draw(); } }); li.append(b, name + ": " + n); return li; })); sum.textContent = [...beds.values()].reduce((a, b) => a + b, 0) + " plants"; };
        add.onsubmit = (e) => { e.preventDefault(); if (bed.value) { beds.set(bed.value, 1); bed.value = ""; draw(); } };
        fetch("beds.json").then((r) => r.json()).then((rows) => { for (const [k, v] of rows) beds.set(k, v); draw(); }, () => { beds.set("Tomatoes", 6); beds.set("Beans", 4); draw(); });
        </script>
        """,
        "ripening": head + """
        <h2>Ripe by week</h2><svg viewBox="0 0 320 150" style="width:100%" id="c"></svg><input type="range" min="1" max="12" value="6" id="r" aria-label="Week" style="width:100%"><output id="o"></output>
        <script>const d=()=>{c.innerHTML=Array.from({length:12},(_,i)=>{const h=20+110*Math.exp(-((i+1-r.value)**2)/9);return `<rect x="${i*26+4}" y="${145-h}" width="20" height="${h}" rx="4" fill="${i+1==r.value?"#c8502f":"#e6a15a"}"/>`}).join("");o.textContent="Week "+r.value};r.oninput=d;d();</script>
        """,
        "scene": """
        <!doctype html><meta charset="utf-8"><body><script>
        const canvas = document.createElement("canvas"), g = canvas.getContext("2d"); document.body.append(canvas);
        const leaves = Array.from({ length: 60 }, () => [Math.random(), Math.random(), Math.random()]);
        const frame = (t) => { const w = canvas.width = innerWidth * devicePixelRatio, h = canvas.height = innerHeight * devicePixelRatio; canvas.style.cssText = "width:100vw;height:100vh;display:block"; g.fillStyle = "#20352b"; g.fillRect(0, 0, w, h);
          for (const [x, y, s] of leaves) { g.fillStyle = `hsl(${20 + 40 * s} 80% 55%)`; g.beginPath(); g.ellipse(((x + Math.sin(t / 2000 + s * 9) / 20) % 1) * w, ((y + t / 9000 * (.4 + s)) % 1) * h, 10 + 14 * s, 6 + 6 * s, t / 900 * s, 0, 7); g.fill(); } requestAnimationFrame(frame); };
        requestAnimationFrame(frame);
        </script>
        """,
        "guide": head + "<h2>Field guide</h2>" + (1 ... 24).map {
            "<details\($0 == 1 ? " open" : "")><summary style=\"padding:8px 0\">Plant \($0)</summary><p>Sow after the last frost, a hand apart, and water in the morning.</p></details>"
        }.joined(),
        "keeps-touches": head + """
        <div id="pad" style="height:230px;border-radius:12px;background:#8882;touch-action:none"><button class="b" id="t" style="margin:16px">Tap: 0</button></div>
        <script>let n=0;t.onclick=()=>t.textContent="Tap: "+ ++n;for(const k of ["touchstart","touchmove","pointerdown","pointermove","wheel"])document.addEventListener(k,(e)=>e.preventDefault(),{passive:false});</script>
        """,
    ]
}
#endif
