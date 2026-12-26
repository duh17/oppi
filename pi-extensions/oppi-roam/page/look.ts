// What the app draws instead of the page: the name, the menu and the one main button. The page's own heading of that name
// and its own button with `data-main` are marked (`SAID`), and the stylesheet hides what is marked.

import { cut } from "../phone/text.ts";
import type { WidgetFrames } from "./frames.ts";

/**
 * A command of the thing's as the app's menu has it: Roam's commands say no symbol and no state. `destructive`: its plugin
 * declared it with this word, which Roam's own type doesn't have.
 */
export type MenuRow = { readonly id: string; readonly title: string; readonly destructive?: true };
export type MainButton = { readonly title: string; readonly of: Element; press(): void };

/** The mark of what the app says in the page's place. */
export const SAID = "data-oppi-said";
/** What lies over the page while it is open: the app's floating button would cover it. A list to choose from may also be part of the page. */
const OVER = `[role="dialog"],[role="alertdialog"],[role="menu"],[role="listbox"]:not([data-oppi-thing] *)`;

/** A button's words for the app, "" for none. */
export const buttonTitle = (words: unknown): string => (typeof words === "string" ? cut(words.trim().replaceAll(/\s+/g, " "), 60) : "");

/** The page's main button: in the topmost sheet while one is open, else anywhere. None while it can't be pressed: then the page shows its own. */
function mainIn(over: Element | undefined): MainButton | undefined {
  for (const of of (over ?? document).querySelectorAll<HTMLElement>("[data-main]")) {
    const title = buttonTitle(of.textContent?.trim() || of.ariaLabel);
    if (title !== "" && !of.matches(`:disabled,[aria-disabled="true"]`) && (of.hasAttribute(SAID) ? of.parentElement : of)?.checkVisibility()) return { title, of, press: () => of.click() };
  }
  return undefined;
}
/** Marks `elements` in the page, and nothing else any more. */
function mark(elements: readonly Element[]): void {
  for (const each of document.querySelectorAll(`[${SAID}]`)) if (!elements.includes(each)) each.removeAttribute(SAID);
  for (const each of elements) if (!each.hasAttribute(SAID)) each.setAttribute(SAID, "");
}

/**
 * Marks what the app says of the page called `title`, and tells `changed` its main button, the page's own before a widget's,
 * now and after each change, until the answered function is called.
 */
export function watchLook(title: string, frames: WidgetFrames, changed: (main: MainButton | undefined) => void): () => void {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const look = () => {
    timer = undefined;
    const over = [...document.querySelectorAll(OVER)].findLast((each) => each.checkVisibility());
    const main = mainIn(over);
    const named = (each: Element | null): each is Element => title !== "" && each?.textContent?.trim() === title.trim();
    // With the button a heading fills, where a name is changed by a tap: an empty one would stay.
    const headings = [...document.querySelectorAll("h1,h2")].filter((each) => named(each) && each.closest(OVER) === null).map((each) => [each.closest("button")].find(named) ?? each);
    mark(main ? [...headings, main.of] : headings);
    changed(main ?? (over ? undefined : frames.main()));
  };
  // A timer, for a page nobody sees draws no frames.
  const later = () => void (timer ??= setTimeout(look, 30));
  frames.changed = later;
  const watch = new MutationObserver(later);
  watch.observe(document.body, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ["data-main", "disabled", "aria-disabled", "aria-label", "hidden", "data-open", "data-closed"] });
  look();
  return () => {
    frames.changed = () => {};
    watch.disconnect();
    clearTimeout(timer);
    mark([]);
  };
}
