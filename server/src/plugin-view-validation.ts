import { EXTENSION_UI_SURFACE_ICON_NAMES } from "./shared/extension-surface-icons.js";
import { isServerFeature } from "./server-features.js";

/** The action the app sends to read a page again: a pull to refresh, and Retry on a failed page. */
export const VIEW_REFRESH_ACTION = "refresh";

/**
 * The app places a built-in view may own: `pinned`, the sidebar's Pinned (and `oppi://pins`). The
 * app keeps the place's row, command and links, and opens the view there.
 */
export const APP_PLACES = ["pinned"] as const;
export type AppPlace = (typeof APP_PLACES)[number];

const ICONS = new Set<string>(EXTENSION_UI_SURFACE_ICON_NAMES);
const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const isText = (value: unknown): value is string => typeof value === "string" && value.length > 0;

/** Why a contributed view cannot be served, or undefined. Checked when the host composes. */
export function viewProblem(value: unknown): string | undefined {
  if (!isRecord(value)) return "not an object";
  if (typeof value.id !== "string" || !/^[a-z][a-z0-9._-]*$/.test(value.id))
    return "its id must be a lowercase dotted name";
  if (!isText(value.title)) return "it has no title";
  if (!ICONS.has(value.icon as string))
    return `icon ${JSON.stringify(value.icon)} is not an allowed symbol`;
  if (typeof value.load !== "function") return "it has no load function";
  if (typeof value.page !== "function") return "it has no page function";
  if (value.watch !== undefined && typeof value.watch !== "function")
    return "its watch is not a function";
  if (value.placement !== undefined) {
    const problem = placementProblem(value.placement);
    if (problem) return `its placement ${problem}`;
  }
  if (value.actions !== undefined) {
    if (!isRecord(value.actions)) return "its actions are not an object";
    for (const [name, action] of Object.entries(value.actions)) {
      const problem = actionProblem(name, action);
      if (problem) return `action ${JSON.stringify(name)} ${problem}`;
    }
  }
  return undefined;
}

function placementProblem(value: unknown): string | undefined {
  if (!isRecord(value)) return "is not an object";
  const { at } = value;
  if (at === "place")
    return (APP_PLACES as readonly unknown[]).includes(value.place)
      ? undefined
      : `names ${JSON.stringify(value.place)}, which is not an app place`;
  if (at !== "sidebar" && at !== "settings" && at !== "serverMenu" && at !== "chat")
    return "must be sidebar(), settings(), serverMenu(), chat() or appPlace()";
  const ordered = typeof value.order === "number" && Number.isFinite(value.order);
  if (!ordered && !(at === "chat" && value.order === undefined)) return "has no order number";
  if (at === "chat") {
    if (value.opens !== undefined && value.opens !== "drawer" && value.opens !== "pane")
      return "opens neither a drawer nor a pane";
    if (value.size !== undefined && !["narrow", "regular", "wide"].includes(value.size as string))
      return "has a size other than narrow, regular or wide";
    if (value.pinnable !== undefined && typeof value.pinnable !== "boolean")
      return "has a pinnable that is not true or false";
    if (value.inLists !== undefined && typeof value.inLists !== "boolean")
      return "has an inLists that is not true or false";
    return undefined;
  }
  if (at === "serverMenu") {
    if (value.listedWhen !== undefined && typeof value.listedWhen !== "function")
      return "has a listedWhen that is not a function";
    return undefined;
  }
  if (value.workspace !== undefined && typeof value.workspace !== "boolean")
    return "has a workspace that is not true or false";
  if (value.feature !== undefined && !isServerFeature(value.feature))
    return `names ${JSON.stringify(value.feature)}, which is not a feature switch`;
  if (at === "settings" && value.topic !== undefined && value.topic !== "voice")
    return "has a topic other than voice";
  return undefined;
}

function actionProblem(name: string, value: unknown): string | undefined {
  if (name === VIEW_REFRESH_ACTION) return "is the host's own";
  if (!isRecord(value)) return "is not an object";
  if (!isText(value.title)) return "has no title";
  if (typeof value.run !== "function") return "has no run function";
  if (value.symbol !== undefined && !ICONS.has(value.symbol as string))
    return `has symbol ${JSON.stringify(value.symbol)}, which is not an allowed symbol`;
  if (value.role !== undefined && value.role !== "destructive")
    return "has a role other than destructive";
  if (value.pending !== undefined && !isText(value.pending)) return "has an empty pending";
  if (
    value.confirm !== undefined &&
    !(isRecord(value.confirm) && isText(value.confirm.title) && isText(value.confirm.button))
  )
    return "has a confirm without a title and a button";
  return undefined;
}
