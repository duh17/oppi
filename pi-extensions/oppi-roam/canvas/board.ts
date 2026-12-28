// All that the canvas knows of Roam's board beyond its public contract (`@earendil-works/pi-roam/v1/canvas`): the names in
// its page, its commands, and how it takes a pointer. None of it is promised to plugins. Where a name is gone, nothing here
// takes hold and the board is as Roam made it; `test/canvas-page.test.ts` notices.

/** The board's commands that its bar has a control for. */
export const COMMANDS = { pen: "pi.canvas.pen", text: "pi.canvas.text", eraser: "pi.canvas.eraser", undo: "pi.canvas.undo", redo: "pi.canvas.redo" } as const;
const SURFACE = "[data-canvas-surface]";
const BAR = "[data-canvas-bar]";
const CLEAR = "[data-canvas-clear]";
/** Ours, on the surface, from its first touch on: Roam's hint on an empty board would stay under the first line. */
const TOUCHED = "data-oppi-touched";

/** The tool in the person's hand: "pen", "text" or "eraser". */
export const toolNow = (): string | undefined => document.querySelector<HTMLElement>(`${BAR} [data-tool][aria-pressed="true"]`)?.dataset.tool;

/** The bar's Clear, which only an Admin has: Roam asks before it does it. */
export const clearButton = () => document.querySelector<HTMLElement>(CLEAR);

/**
 * The bar for a finger: each control 44 points, sixteen in one row on an iPad mini, eight in each of two on an iPhone, three
 * rows on the narrowest, and whoever else is here in another. Left off are Send to agent, for which the app has Send to Chat, the person's own name, and
 * Clear, which is in the app's menu.
 */
export const STYLE = `
${BAR} { flex-wrap: wrap; gap: 0 2px; padding: 4px 8px; overflow: visible; background: var(--semantic-color-background-canvas); }
${BAR} > * { gap: 0 !important; }
${BAR} button { box-sizing: border-box; flex: none; inline-size: 44px !important; block-size: 44px !important; min-inline-size: 0 !important; min-block-size: 0 !important; border-radius: 0; }
${BAR} button[aria-pressed="true"]::before { inline-size: 36px !important; block-size: 36px !important; border-radius: 50%; background: var(--semantic-color-background-fill-secondary) !important; }
${BAR} button[data-color] { position: relative; border-radius: 50%; inline-size: 30px !important; block-size: 30px !important; margin: 7px; }
${BAR} button[data-color]::after { content: ""; position: absolute; inset: -9px; }
${BAR} [data-canvas-who] { gap: 8px !important; padding-block: 12px; }
${BAR} [data-canvas-who]:not(:has(button)), ${BAR} li[data-canvas-present] { display: none; }
${BAR} [data-canvas-who] button { position: relative; border-radius: var(--semantic-dimension-radius-full); inline-size: auto !important; block-size: auto !important; }
${BAR} [data-canvas-who] button::after { content: ""; position: absolute; inset: -12px -4px; }
[data-canvas-send], ${CLEAR} { display: none !important; }
${SURFACE}[${TOUCHED}]:not([data-cursor="default"]) ~ p { display: none; }
@media (width < 736px) {
  ${BAR} { justify-content: center; }
  ${BAR} > span:empty { display: none; }
  ${BAR} > :has([data-color]) { order: 1; }
  ${BAR} > [data-canvas-who] { order: 2; }
}
@media (width < 372px) {
  ${BAR} > :has([data-color]) { display: contents; }
  ${BAR} [data-color] { order: 1; }
}
`;

/** How far a finger moves before the board does, in points: a resting hand moves a little too. */
const SLACK = 8;
type Point = Pick<PointerEvent, "clientX" | "clientY">;
type Finger = { readonly target: Element; first: PointerEvent | undefined; last: Point };

/**
 * Pen and fingers apart on the board, until the answered function is called. While the pen is down no hand counts: what one had
 * begun is taken back, and it stays out until it is lifted. All points the pen gave go on, where a page gets those of one frame
 * as one. Where `pencilOnly` says so, one finger moves the board under any tool, by its way for the middle button; two pinch,
 * as they do in Roam; and a tap writes a text while that is the tool.
 */
export function hands(pencilOnly: () => boolean): () => void {
  let pen: number | undefined;
  /** Those on the board. `first`: the board hasn't heard of it yet. */
  const fingers = new Map<number, Finger>();
  const palms = new Set<number>();
  const say = (type: string, from: PointerEvent, target: Element, more: PointerEventInit = {}) => {
    const { pointerId, pointerType, isPrimary, clientX, clientY, pressure, button, buttons } = from;
    target.dispatchEvent(new PointerEvent(type, { bubbles: true, cancelable: true, composed: true, pointerId, pointerType, isPrimary, clientX, clientY, pressure, button, buttons, ...more }));
  };
  /** The board hears of `finger` now, as of the middle button, where it is. */
  const move = (finger: Finger) => {
    const { first, last, target } = finger;
    if (first === undefined) return;
    finger.first = undefined;
    say("pointerdown", first, target, { clientX: last.clientX, clientY: last.clientY, button: 1, buttons: 4 });
  };
  const heard: Readonly<Record<string, (event: PointerEvent, board: Element) => boolean>> = {
    pointerdown: (event, target) => {
      if (event.pointerType === "pen") {
        for (const [id, finger] of fingers) {
          palms.add(id);
          if (finger.first === undefined) say("pointercancel", event, finger.target, { pointerId: id, pointerType: "touch" });
        }
        fingers.clear();
        pen = event.pointerId;
        return true;
      }
      if (event.pointerType !== "touch") return true;
      if (pen !== undefined) {
        palms.add(event.pointerId);
        return false;
      }
      const waits = pencilOnly() && fingers.size === 0;
      for (const finger of fingers.values()) move(finger);
      fingers.set(event.pointerId, { target, first: waits ? event : undefined, last: event });
      return !waits;
    },
    pointermove: (event, target) => {
      if (palms.has(event.pointerId)) return false;
      const finger = fingers.get(event.pointerId);
      if (finger?.first !== undefined) {
        const { clientX, clientY } = finger.first;
        if (Math.hypot(event.clientX - clientX, event.clientY - clientY) < SLACK) return false;
        finger.last = event;
        move(finger);
        return true;
      }
      const all = event.pointerId === pen ? event.getCoalescedEvents() : [];
      if (all.length < 2) return true;
      // Each has its own point also for who asks it for those of its frame.
      for (const one of all) say("pointermove", event, target, { clientX: one.clientX, clientY: one.clientY, pressure: one.pressure, coalescedEvents: [one] });
      return false;
    },
    pointerup: (event) => {
      const finger = fingers.get(event.pointerId);
      const goes = ended(event);
      if (finger?.first === undefined) return goes;
      if (toolNow() === "text") for (const type of ["pointerdown", "pointerup"]) say(type, finger.first, finger.target, { button: 0, buttons: type === "pointerdown" ? 1 : 0 });
      return false;
    },
    pointercancel: (event) => ended(event),
  };
  /** Whether the board has heard of it. */
  const ended = ({ pointerId }: PointerEvent): boolean => {
    if (pointerId === pen) pen = undefined;
    const waited = fingers.get(pointerId)?.first !== undefined;
    fingers.delete(pointerId);
    return !palms.delete(pointerId) && !waited;
  };
  const stop = new AbortController();
  for (const [type, goesOn] of Object.entries(heard))
    // Before the board, and before what else listens on the page. The page's own are what `say` made.
    window.addEventListener(
      type,
      (event) => {
        const pointer = event as PointerEvent;
        const board = pointer.isTrusted && pointer.target instanceof Element ? pointer.target.closest(SURFACE) : null;
        if (type === "pointerdown") board?.setAttribute(TOUCHED, "");
        if (board !== null && !goesOn(pointer, board)) pointer.stopImmediatePropagation();
      },
      { capture: true, signal: stop.signal },
    );
  return () => stop.abort();
}
