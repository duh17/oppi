// What a thing's page and the app around it say to each other, over the host bridge v1 the app speaks with every page of
// Roam's: WebKit's message handler `piHost` to the app, the window's event `pi-host` from it. Roam's own bridge passes over
// these kinds. A frame in the page can't send the event, for the window isn't its own. The handler WebKit gives to every
// frame: there it is the app that takes nothing but the main frame's words, of its server's origin.

import type { MainButton, MenuRow } from "./look.ts";

/** What the page is, sent whole at each change. `title` "" until it is known. */
export type PageSaid = { readonly title: string; readonly thing: string; readonly menu: readonly MenuRow[]; readonly main: Pick<MainButton, "title"> | null };

const COLORS = ["background", "surface", "text", "secondaryText", "tint", "onTint", "fill", "separator"] as const;
/** The app's look, each value of a closed list and checked here: never CSS text. */
export type Dress = { readonly scheme?: "light" | "dark"; readonly corner?: number; readonly textSize?: number; /** Only the pen draws, as iOS has it: for `parts.tsx`. */ readonly pencilOnly?: boolean } & { readonly [name in (typeof COLORS)[number]]?: string };

/** The least and most a length may be, in points, which are the page's pixels. */
const LENGTHS = { corner: [0, 40], textSize: [10, 40] } as const;

/** What of `values` is a value this page knows; the rest is passed over, for a newer app may say more. */
export function dressOf(values: unknown): Dress {
  const given = (typeof values === "object" && values !== null ? values : {}) as Readonly<Record<string, unknown>>;
  const taken: Record<string, string | number | boolean> = {};
  if (given.scheme === "light" || given.scheme === "dark") taken.scheme = given.scheme;
  if (typeof given.pencilOnly === "boolean") taken.pencilOnly = given.pencilOnly;
  for (const name of COLORS) if (typeof given[name] === "string" && /^#[\da-f]{8}$/i.test(given[name])) taken[name] = given[name];
  for (const [name, [least, most]] of Object.entries(LENGTHS)) {
    const value = given[name];
    if (typeof value === "number" && value >= least && value <= most) taken[name] = value;
  }
  return taken;
}

const GESTURES = ["doubleTap", "squeeze", "twoFingerTap"] as const;
/** What a person does with the pen, or two fingers, that iOS tells the app alone. */
export type PencilGesture = (typeof GESTURES)[number];

export type AppSaid = { readonly kind: "pencil"; readonly gesture: PencilGesture } | { readonly kind: "dress"; readonly dress: Dress } | { readonly kind: "run"; readonly id: string } | { readonly kind: "main"; readonly thing: string | undefined };
function said(message: unknown): AppSaid | undefined {
  const { kind, version, values, id, thing, gesture } = (typeof message === "object" && message !== null ? message : {}) as Readonly<Record<string, unknown>>;
  if (kind === "oppi.dress" && version === 1) return { kind: "dress", dress: dressOf(values) };
  if (kind === "oppi.run" && typeof id === "string") return { kind: "run", id };
  if (kind === "oppi.pencil") {
    const known = GESTURES.find((each) => each === gesture);
    return known && { kind: "pencil", gesture: known };
  }
  return kind === "oppi.main" ? { kind: "main", thing: typeof thing === "string" ? thing : undefined } : undefined;
}

type Channel = { postMessage(message: unknown): void };
/** Where the page speaks to the app that shows it; undefined in a browser. */
export function appChannel(): Channel | undefined {
  const { webkit } = globalThis as { readonly webkit?: { readonly messageHandlers?: { readonly piHost?: Channel } } };
  return webkit?.messageHandlers?.piHost;
}

/** Tells `heard` what the app says, until the answered function is called. */
export function hear(heard: (message: AppSaid) => void): () => void {
  const listener = (event: Event) => {
    const message = said((event as CustomEvent<unknown>).detail);
    if (message) heard(message);
  };
  addEventListener("pi-host", listener);
  return () => removeEventListener("pi-host", listener);
}

export const tellPage = (page: PageSaid) => appChannel()?.postMessage({ kind: "oppi.page", version: 1, ...page });
export const tellOpen = (link: string) => appChannel()?.postMessage({ kind: "oppi.open", link });
