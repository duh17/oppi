// What plugins, and this one's canvas (`canvas/`), add to a thing's page in the app, by its kind (`docs/plugins.md`, "Add to
// a thing's page in the app"). A component of theirs, which draws what it likes or nothing, and a stylesheet. Both are there
// only while such a thing shows in the app's page: in a browser, or an app of Roam's own, nobody renders the one or adds the
// other.

import { type ComposeContext, type RegistryTable, reportError, type ThingId, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { type Target, useLocate, useRegistry } from "@earendil-works/pi-roam/v1/web";
import { CommandMenu, commandsAt, runCommand } from "@earendil-works/pi-roam/v1/web/kit";
import { Component, type ComponentType, type ReactNode, useCallback, useLayoutEffect, useSyncExternalStore } from "react";
import { oppiMobile } from "../plugin.ts";
import type { PencilGesture } from "./host.ts";

export type PagePartProps = {
  readonly workspace: WorkspaceId;
  readonly thing: ThingId;
  /** Whether only the pen draws, as its person has it in iOS; undefined until the app says, and in one that doesn't. */
  readonly pencilOnly: boolean | undefined;
  /** Tells `heard` the pen's gestures, which iOS gives the app alone, until the answered function is called. What each does is yours. */
  readonly onPencil: (heard: (gesture: PencilGesture) => void) => () => void;
  /** Runs a command of the thing's view by its id, as a press in the app's menu does; false when the view has none now. */
  readonly run: (command: string) => boolean;
};
export type PagePart = {
  /** The kind of the things whose page it adds to. */
  readonly kind: string;
  /** Rendered within the thing's page, so `useCommand` there puts a command into the app's menu. */
  readonly component?: ComponentType<PagePartProps>;
  /** CSS, after Roam's own. */
  readonly style?: string;
  /** The ids of the commands the page has a control for already: the app's menu leaves them out. They run as before. */
  readonly shown?: readonly string[];
};
type Part = PagePart & { readonly plugin: string };
/** The parts by kind, in the plugins' order. Any plugin may contribute an array of them. */
export const PageParts = oppiMobile.registry<readonly PagePart[], ReadonlyMap<string, readonly Part[]>>("page-parts", { version: 1 });

/** What a plugin contributed as a part; undefined for what is none, or can't be read. */
function partOf(value: unknown, plugin: string): Part | undefined {
  try {
    const { kind, component, style, shown } = value as Partial<PagePart>;
    // A component may be an object, as one that `memo` made.
    const sound = (style === undefined || typeof style === "string") && (component === undefined || typeof component === "function" || typeof component === "object") && (shown === undefined || (Array.isArray(shown) && shown.every((each) => typeof each === "string"))) && (component ?? style ?? shown) !== undefined;
    return typeof kind === "string" && sound ? { kind, plugin, ...(component ? { component } : {}), ...(style ? { style } : {}), ...(shown ? { shown } : {}) } : undefined;
  } catch {
    return undefined;
  }
}

/** Composes `PageParts` after `own`, this plugin's own: values come unchecked from other plugins, and a wrong one takes only itself away. */
export function composeParts(own: PagePart, table: RegistryTable<readonly PagePart[]>, { report }: ComposeContext): ReadonlyMap<string, readonly Part[]> {
  const parts = new Map<string, readonly Part[]>([[own.kind, [{ ...own, plugin: "oppi.mobile" }]]]);
  for (const { plugin, value } of table)
    for (const each of Array.isArray(value) ? value : [value]) {
      const part = partOf(each, plugin);
      if (part) parts.set(part.kind, [...(parts.get(part.kind) ?? []), part]);
      else report({ message: "what it adds to a thing's page is no part of one", plugins: [plugin] });
    }
  return parts;
}

/** The commands of the thing that shows: of its view, of what is added to it and on itself, never the page's (Home, Plugins, a theme). */
export const ownCommands = () => commandsAt(null).filter(({ scope }) => scope.kind === "view");

let pencilOnly: boolean | undefined;
const waiting = new Set<() => void>();
const listeners = new Set<(gesture: PencilGesture) => void>();
/** What the app says for the parts. One that throws at a gesture keeps it from no other. */
export const toParts = {
  pencilOnly: (now: boolean | undefined): void => {
    pencilOnly = now;
    for (const each of waiting) each();
  },
  pencil: (gesture: PencilGesture): void => {
    for (const heard of listeners)
      try {
        heard(gesture);
      } catch (error) {
        reportError("oppi.mobile: a part of a thing's page at the pen's gesture", error);
      }
  },
};
const watchPencilOnly = (listener: () => void) => {
  waiting.add(listener);
  return () => void waiting.delete(listener);
};
const onPencil: PagePartProps["onPencil"] = (heard) => {
  listeners.add(heard);
  return () => void listeners.delete(heard);
};

const NONE: readonly Part[] = [];
/** What plugins add to the page of thing `target`; nothing until its kind is known. */
export function usePartsOf(target: Extract<Target, { kind: "thing" }> | undefined): readonly Part[] {
  const parts = useRegistry(PageParts);
  const located = useLocate(target);
  const kind = located.kind === "ready" && located.row && "kind" in located.row ? located.row.kind : undefined;
  return (kind === undefined ? undefined : parts?.get(kind)) ?? NONE;
}

/** Shows what plugins add to the page of thing `target`. */
export function Parts({ target }: { readonly target: Extract<Target, { kind: "thing" }> }) {
  return usePartsOf(target).map((part, at) => <OnePart key={`${part.plugin} ${at}`} part={part} target={target} />);
}

function OnePart({ part: { plugin, component: View, style }, target: { workspace, thing } }: { readonly part: Part; readonly target: Extract<Target, { kind: "thing" }> }) {
  const only = useSyncExternalStore(watchPencilOnly, () => pencilOnly);
  const menu = useRegistry(CommandMenu);
  const run = useCallback((command: string) => {
    const found = ownCommands().find((each) => each.command === command);
    if (found) runCommand(command, () => found.handler.run(undefined), menu);
    return found !== undefined;
  }, [menu]);
  useLayoutEffect(() => {
    if (style === undefined) return;
    // Roam's page takes no `<style>`.
    const sheet = new CSSStyleSheet();
    sheet.replaceSync(style);
    document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
    return () => void (document.adoptedStyleSheets = document.adoptedStyleSheets.filter((each) => each !== sheet));
  }, [style]);
  return View === undefined ? null : (
    <Boundary View={View} plugin={plugin}>
      <View workspace={workspace} thing={thing} pencilOnly={only} onPencil={onPencil} run={run} />
    </Boundary>
  );
}

type BoundaryProps = { readonly plugin: string; readonly View: ComponentType<PagePartProps>; readonly children: ReactNode };
type BoundaryState = { readonly View: ComponentType<PagePartProps>; readonly failed: boolean };
/** A part that throws goes, and the thing stays; new code of it is tried again. As Roam's own around what a page holds. */
class Boundary extends Component<BoundaryProps, BoundaryState> {
  override state: BoundaryState = { View: this.props.View, failed: false };
  static getDerivedStateFromProps({ View }: BoundaryProps, state: BoundaryState): BoundaryState | null {
    return View === state.View ? null : { View, failed: false };
  }
  static getDerivedStateFromError(): Partial<BoundaryState> {
    return { failed: true };
  }
  override componentDidCatch(error: unknown): void {
    reportError(`oppi.mobile: what ${this.props.plugin} adds to a thing's page`, error);
  }
  override render(): ReactNode {
    return this.state.failed ? null : this.props.children;
  }
}
