// HTML widgets inside a thing's page. Each runs in a sandboxed frame of an origin of its own, which nothing of the page's
// reaches but the messages Roam's widget view speaks with it. By its message `run` the page brings a frame the base style and
// has its main button told. That message is Roam's own, with no promise to plugins: should it change, a widget shows as it is
// written and keeps its button (`test/thing-page.test.ts` notices).
//
// A frame is untrusted. All it can do here is name a main button, and have a press of the app's come to it.

import type { Dress } from "./host.ts";
import { buttonTitle, type MainButton } from "./look.ts";

/** Roam's `BRIDGE_CHANNEL` in its plugin `html-widgets`. */
const ROAMS = "pi.html-widgets";
const OURS = "oppi.mobile";
const FRAMES = `iframe[src*="/x/pi.html-widgets/"]`;
/** The page shows a frame once it has this mark (`page.css`). */
const DRESSED = "data-oppi-dressed";

/** The look's names for a widget's own rules. In docs/plugins.md, so they stay. */
const NAMES = { background: "--app-background", surface: "--app-surface", text: "--app-text", secondaryText: "--app-secondary-text", tint: "--app-tint", onTint: "--app-on-tint", fill: "--app-fill", separator: "--app-separator" } as const;

/**
 * WebKit on iOS paints an empty checkbox and a text field pure black in the dark, whatever is under them. The lighter of the
 * two shows for the one, which leaves its line, its mark and the accent; the other, which has no mark, gets the look's own.
 */
const DARK_CONTROLS = `input:is([type=checkbox],[type=radio]){mix-blend-mode:lighten}textarea,input:is(:not([type]),[type=text],[type=search],[type=email],[type=url],[type=tel],[type=number],[type=password]){background:var(--app-fill);color:var(--app-text);border:1px solid var(--app-separator);border-radius:8px}`;

/**
 * The base style. In a layer, before anything of the widget's: any rule of its own beats it. `colors`: whether the page's go
 * with it (see `RUN`).
 */
function baseStyle(dress: Dress): { readonly base: string; readonly colors: string } {
  const values = Object.entries(NAMES).flatMap(([name, property]) => (dress[name as keyof typeof NAMES] ? `${property}:${dress[name as keyof typeof NAMES]}` : []));
  if (dress.corner !== undefined) values.push(`--app-corner:${dress.corner}px`);
  return {
    base: `:root{${values.join(";")}}html{font:${dress.textSize ?? 17}px/1.4 -apple-system,system-ui,sans-serif;-webkit-text-size-adjust:100%;-webkit-tap-highlight-color:transparent;touch-action:manipulation}body{margin:16px}button,input,select,textarea{font:inherit}`,
    colors: `:root{color-scheme:${dress.scheme ?? "light dark"};accent-color:var(--app-tint)}html{background:var(--app-background);color:var(--app-text)}${dress.scheme === "dark" ? DARK_CONTROLS : ""}`,
  };
}

/**
 * Runs in the frame, each time with the style as it is now. In the dark a widget with any colour of its own keeps the
 * browser's light page, for which such colours are chosen: half of each would be dark words on a dark page. A drawing has
 * colours of its own, for it is black where it names none, unless it goes by the look's names or the words' colour.
 */
const RUN = `const key = Symbol.for("oppi.mobile");
globalThis[key] ??= (() => {
  const post = (message) => parent.postMessage({ channel: ${JSON.stringify(OURS)}, ...message }, "*");
  const style = document.createElement("style");
  const free = "(?:var\\\\(--app-|inherit|transparent|none|currentcolor|initial|unset|url\\\\(#)";
  const inRule = new RegExp("(?:^|[;{\\\\s])(?:color|fill|stroke|background(?:-color|-image)?)\\\\s*:(?!\\\\s*" + free + ")", "i");
  const inMark = new RegExp("^\\\\s*" + free, "i"), follows = /currentcolor|var\\(--app-/i;
  let sheets = -1, inSheets = false, drawn = "";
  /** The style sheets are read again when there is another one. */
  const read = () => {
    if (document.styleSheets.length === sheets) return;
    sheets = document.styleSheets.length;
    drawn = "";
    for (const sheet of document.styleSheets) {
      if (sheet.ownerNode === style) continue;
      try { for (const rule of sheet.cssRules) { drawn += /fill|stroke/.test(rule.cssText) ? rule.cssText : ""; inSheets ||= inRule.test(rule.cssText); } } catch { inSheets = true; }
    }
  };
  const hasOwn = () => {
    read();
    return inSheets || document.querySelector("canvas") !== null
      || [...document.querySelectorAll("[style]")].some((each) => inRule.test(each.getAttribute("style")))
      || [...document.querySelectorAll("[fill],[stroke],[bgcolor],[color]")].some((each) => ["fill", "stroke", "bgcolor", "color"].some((name) => each.hasAttribute(name) && !inMark.test(each.getAttribute(name))))
      || [...document.querySelectorAll("svg")].some((each) => !follows.test(each.outerHTML + drawn));
  };
  let now, main, told, owns = false;
  const draw = () => {
    const text = now ? "@layer oppi{" + now.base + (now.dark && owns ? "" : now.colors) + "}" : "";
    style.textContent = text + "[data-oppi-said]{display:none!important}";
    if (!style.isConnected) document.documentElement.prepend(style);
  };
  /** Its own scripts may draw after it loaded. */
  const judge = () => {
    if (owns || !now?.dark || document.readyState === "loading" || !hasOwn()) return;
    owns = true;
    draw();
  };
  const look = () => {
    judge();
    main = [...document.querySelectorAll("[data-main]")].find((each) => !each.matches(":disabled") && (each.hasAttribute("data-oppi-said") ? each.parentElement : each).checkVisibility());
    for (const each of document.querySelectorAll("[data-oppi-said]")) if (each !== main) each.removeAttribute("data-oppi-said");
    if (main && !main.hasAttribute("data-oppi-said")) main.setAttribute("data-oppi-said", "");
    const title = main ? main.textContent.trim() || main.ariaLabel || "" : "";
    if (title !== told) post({ kind: "main", title: told = title });
  };
  let timer;
  const start = () => {
    draw();
    look();
    new MutationObserver(() => { timer ??= setTimeout(() => { timer = undefined; look(); }, 30); }).observe(document, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ["data-main", "disabled", "hidden", "class", "style", "aria-label", "fill", "stroke"] });
  };
  if (document.readyState === "loading") addEventListener("DOMContentLoaded", start, { once: true }); else queueMicrotask(start);
  return { dress: (style) => { now = style; judge(); draw(); }, press: () => main?.click() };
})();
`;

/** The widgets' part of a page: `dress` styles every frame there is and will be; `main` is the button of the frame that shows. */
export class WidgetFrames {
  #dress: Dress | undefined;
  readonly #titles = new WeakMap<HTMLIFrameElement, string>();
  /** Called after a frame named another main button. */
  changed: () => void = () => {};
  readonly #heard = (event: MessageEvent<unknown>): void => {
    const { channel, kind, id, title } = (typeof event.data === "object" && event.data !== null ? event.data : {}) as Readonly<Record<string, unknown>>;
    if (channel !== ROAMS && channel !== OURS) return;
    const frame = this.#all().find((each) => each.contentWindow === event.source);
    if (frame === undefined) return;
    if (channel === ROAMS && kind === "ready") {
      this.#titles.delete(frame);
      this.#style(frame);
    }
    else if (channel === ROAMS && kind === "answer" && id === OURS) frame.setAttribute(DRESSED, "");
    else if (channel === OURS && kind === "main") {
      this.#titles.set(frame, buttonTitle(title));
      this.changed();
    }
  };

  constructor() {
    addEventListener("message", this.#heard);
  }

  dress(dress: Dress): void {
    this.#dress = dress;
    for (const frame of this.#all()) this.#style(frame);
  }

  main(): MainButton | undefined {
    const of = this.#all().find((frame) => this.#titles.get(frame) && frame.checkVisibility());
    return of && { title: this.#titles.get(of)!, of, press: () => this.#run(of, "globalThis[key].press();") };
  }

  stop(): void {
    removeEventListener("message", this.#heard);
  }

  #all(): HTMLIFrameElement[] {
    return [...document.querySelectorAll<HTMLIFrameElement>(FRAMES)];
  }

  #style(frame: HTMLIFrameElement): void {
    const style = this.#dress && { ...baseStyle(this.#dress), dark: this.#dress.scheme === "dark" };
    this.#run(frame, `globalThis[key].dress(${JSON.stringify(style)});`);
  }

  #run(frame: HTMLIFrameElement, code: string): void {
    frame.contentWindow?.postMessage({ channel: ROAMS, kind: "run", id: OURS, code: RUN + code }, "*");
  }
}
