// One thing's own Roam page as the app shows it: the thing's view alone, in the app's look. The app draws the name, the menu
// and the main button, which the page tells it, and presses them here (`host.ts`). In a browser none of this is there: an
// address of it goes to where the thing shows.

import { Notice } from "@earendil-works/elanor-react";
import type { FacetHost, FacetSelf, PiRoamPrincipal, ThingId, WorkspaceId } from "@earendil-works/pi-roam/v1";
import {
  type AppProps, appView, Components, componentOf, createPortal, ErrorLine, NotAvailable, pageHold, type RouteShape, Settings, type Target, useAction, useHeld, useHostedRoute, useLinks, useMessages, useMessageText,
  usePageCommands, usePageView, useRegistry,
} from "@earendil-works/pi-roam/v1/web";
import { TitleBarView, type TitleBarViewProps } from "@earendil-works/pi-roam/v1/web/chrome";
import { CommandMenu, Commands, NamedCommandScope, runCommand, type Shown, targetKey, useCommandsVersion, useDrawnPage, useViewOrder } from "@earendil-works/pi-roam/v1/web/kit";
import { TargetCommands } from "@earendil-works/pi-roam/v1/web/things";
import { Fragment, useEffect, useEffectEvent, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { PhoneIcon } from "../pairing/phone-icon.tsx";
import { messages } from "../phone/messages.ts";
import { PageLinks, ThingPage } from "./contract.ts";
import { WidgetFrames } from "./frames.ts";
import { draws, guard, isGuarded, isHere, leaveIt, open, openedPlace, wanted, type Wanted } from "./guard.ts";
import { type AppSaid, type Dress, hear, type PageSaid, tellOpen, tellPage } from "./host.ts";
import { type MainButton, watchLook } from "./look.ts";
import { composeParts, ownCommands, type PagePart, PageParts, Parts, toParts, usePartsOf } from "./parts.tsx";
import "./page.css";
import styles from "./page.module.css";
import { SETTINGS } from "./where.ts";

type Face = "view" | "settings";
const FACE: RouteShape<Face> = {
  parse: ([first, ...rest]) => (first === SETTINGS ? { value: "settings", inner: rest } : { value: "view", inner: first === undefined ? [] : [first, ...rest] }),
  format: (face) => (face === "settings" ? [SETTINGS] : []),
};

/** `own`: what this plugin itself adds to a thing's page. */
export function thingPage(host: FacetHost<PiRoamPrincipal>, self: FacetSelf, own: PagePart): void {
  host.serve(PageParts, { compose: (table, context) => composeParts(own, table, context) });
  appView(self, { id: ThingPage, title: messages.message("oppiTitle"), icon: PhoneIcon, component: ThingView, route: FACE, settingsPiece: "settings", listed: false });
  // Known as the document loads: the app opens this very page in a web view of its own, and it never turns into another.
  guard();
  if (!isGuarded()) return;
  self.contribute(Components, [componentOf(TitleBarView, OwnBar, { replaces: true })]);
  pageHold(self, Told);
}

/** In place of Roam's bar: what plugins put there and a lost connection, in a row, and nothing while there is neither. */
function OwnBar({ items, connection }: TitleBarViewProps) {
  return (
    <div className={styles.bar} data-oppi-bar="">
      {items.map(({ id, node }, at) => <Fragment key={id ?? at}>{node}</Fragment>)}
      {connection}
    </div>
  );
}

/** A command's handle in the app's menu. It names the thing it was offered for: pressed after the page moved on, it is none of the new one's. */
const menuId = (command: string, thing: string) => `${command}@${thing}`;

const NOTHING: PageSaid = { title: "", thing: "", menu: [], main: null };

/** Tells the app what the page is, does what the app says, and shows the page only while it draws what is here (`guard.ts`). */
function Told() {
  const page = useDrawnPage(usePageView());
  const its = page.kind === "app" && page.app.id === ThingPage && page.target?.kind === "thing" && isHere(page.target.workspace, page.target.thing) ? { target: page.target, title: page.end ?? "" } : undefined;
  /** Gone, or not theirs any more, or Roam can't say: the page says that. */
  const nothing = page.kind === "unavailable" || page.kind === "failed";
  const ours = its !== undefined || nothing;
  useLayoutEffect(() => draws(ours), [ours]);
  const thing = its?.target.thing;
  const parts = usePartsOf(its?.target);
  const title = its?.title ?? "";
  const [frames] = useState(() => new WidgetFrames());
  const [main, setMain] = useState<MainButton>();
  const declared = useRegistry(Commands);
  const menuPage = useRegistry(CommandMenu);
  const version = useCommandsVersion();
  const text = useMessageText();
  // Roam's command menu, by a keyboard's keys, leads to all the rest of Roam.
  usePageCommands(false);
  const said = useRef("");
  const tell = (now: PageSaid) => {
    const words = JSON.stringify(now);
    if (words === said.current) return;
    said.current = words;
    tellPage(now);
  };
  const heard = useEffectEvent((message: AppSaid) => {
    if (message.kind === "dress") {
      dressRoot(message.dress);
      frames.dress(message.dress);
      toParts.pencilOnly(message.dress.pencilOnly);
    } else if (message.kind === "pencil") toParts.pencil(message.gesture);
    else if (message.kind === "main") {
      if (message.thing === undefined || message.thing === thing) main?.press();
    } else {
      const found = thing === undefined ? undefined : ownCommands().find(({ command }) => menuId(command, thing) === message.id);
      if (found) runCommand(found.command, () => found.handler.run(undefined), menuPage);
    }
  });
  useLayoutEffect(() => {
    const stop = hear(heard);
    // The app answers with its look.
    tell(NOTHING);
    return stop;
  }, []);
  useEffect(() => () => frames.stop(), [frames]);
  useEffect(() => watchLook(title, frames, (now) => setMain((was) => (was?.of === now?.of && was?.title === now?.title ? was : now))), [title, frames]);
  useEffect(() => void document.documentElement.toggleAttribute("data-oppi-main", main !== undefined), [main]);
  // biome-ignore lint/correctness/useExhaustiveDependencies: the version says when to read the commands again
  const menu = useMemo(() => {
    if (thing === undefined) return [];
    const own = ownCommands();
    const scopes = [...new Set(own.map(({ scope }) => scope))];
    const shown = new Set(parts.flatMap((part) => part.shown ?? []));
    const rows = [...(declared ?? [])].flatMap(([id, { value }]) => {
      const at = own.find(({ command }) => command === id);
      return at === undefined || value.args !== undefined || shown.has(id) ? [] : [{ id: menuId(id, thing), title: text(value.title), ...((value as { readonly destructive?: unknown }).destructive === true ? { destructive: true as const } : {}), depth: scopes.indexOf(at.scope) }];
    });
    // The view's before those on the thing itself, each in the order their plugin declares them.
    return rows.sort((a, b) => a.depth - b.depth).map(({ depth: _, ...row }) => row);
  }, [version, declared, text, thing, parts]);
  useEffect(() => {
    if (thing !== undefined) tell({ title, thing, menu, main: main ? { title: main.title } : null });
    else if (nothing) tell(NOTHING);
  }, [title, thing, menu, main, nothing]);
  const why = useOpening();
  if (why === "") return null;
  // Looks as Roam's own of a command that failed. It has no button, for a press beside an open sheet closes that.
  return createPortal(
    <div className={styles.notice} data-oppi-notice="">
      <Notice.Root live semantic="information"><Notice.Icon /><Notice.Title>{why}</Notice.Title></Notice.Root>
    </div>,
    document.body,
  );
}

/** Puts the look's values on the document, where `page.css` reads them. */
function dressRoot(dress: Dress): void {
  const { scheme, pencilOnly: _, ...values } = dress;
  const root = document.documentElement;
  for (const name of [...root.style]) if (name.startsWith("--oppi-")) root.style.removeProperty(name);
  for (const [name, value] of Object.entries(values)) root.style.setProperty(`--oppi-${name}`, typeof value === "number" ? `${value}px` : value);
  root.dataset.oppiDress = scheme ?? (matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light");
  keepScheme();
}
let kept: MutationObserver | undefined;
/** Holds the page at the app's light or dark over the theme its person chose for Roam in a browser, which Roam writes to the same place. */
function keepScheme(): void {
  const { dataset } = document.documentElement;
  const keep = () => dataset.oppiDress !== undefined && dataset.colorScheme !== dataset.oppiDress && void (dataset.colorScheme = dataset.oppiDress);
  keep();
  kept ??= new MutationObserver(keep);
  kept.observe(document.documentElement, { attributeFilter: ["data-color-scheme"] });
}

const NO_STATE = [] as const;
/** How long the page says why it opened nothing. */
const SAID_MS = 6_000;

/**
 * Has the server place what the guard refused: a thing that lives here is shown here, everything else is the app's to open. The
 * answer says why nothing opened.
 */
function useOpening(): string {
  const places = useHeld(PageLinks, {}, NO_STATE);
  const action = useAction(places.kind === "ready" ? places.held : undefined);
  const { t } = useMessages(messages);
  const [why, setWhy] = useState("");
  const queue = useSyncExternalStore(wanted.watch, wanted.now);
  const openNow = useEffectEvent(async (to: Wanted) => {
    const from = openedPlace() as WorkspaceId | undefined;
    if (places.kind !== "ready" || from === undefined) return;
    if (to.kind === "nowhere") return setWhy(t("pageNowhere"));
    const { plain } = places.held;
    const at = (place: string) => action.overlap((ctx) => plain.place({ workspace: place as WorkspaceId }, ctx));
    let link = await (to.kind === "place" ? at(to.place) : action.overlap((ctx) => plain.thing({ thing: to.thing as ThingId, from }, ctx)));
    if (to.kind === "up") {
      const isHere = link.kind === "done" && link.value === null;
      if (!isHere) leaveIt();
      else if (to.place !== undefined) link = await at(to.place);
    }
    // One that is gone says so by itself.
    setWhy(link.kind === "failed" && to.kind !== "up" ? link.error : "");
    if (link.kind !== "done") return;
    if (link.value !== null) tellOpen(link.value);
    else if (to.kind === "thing") open(to.thing, to.piece);
  });
  const ready = places.kind === "ready";
  useEffect(() => {
    if (!ready) return;
    for (const each of queue) {
      wanted.done(each);
      void openNow(each);
    }
  }, [ready, queue]);
  useEffect(() => {
    if (why === "") return;
    const timer = setTimeout(() => setWhy(""), SAID_MS);
    return () => clearTimeout(timer);
  }, [why]);
  return why;
}

const DEFAULTS = { kind: "default" } as const;

function ThingView({ focus, route }: AppProps<Face>) {
  const links = useLinks();
  useLayoutEffect(() => {
    if (!isGuarded() && focus !== null) links.replace(focus, DEFAULTS);
  }, [focus, links]);
  if (!isGuarded() || focus?.kind !== "thing") return null;
  return (
    <div className={styles.thing} data-oppi-thing="">
      <NamedCommandScope key={targetKey(focus)} name={ThingPage}>
        <TargetCommands target={focus} />
        <Parts target={focus} />
        {route.value === "settings" ? (
          <div className={styles.inset}><Settings target={focus} /></div>
        ) : (
          <OwnView target={focus} piece={route.inner} onPiece={(piece, how) => (how === "push" ? route.go : route.replace)("view", piece)} />
        )}
      </NamedCommandScope>
      <div className={styles.foot} />
    </div>
  );
}

type OnPiece = Parameters<typeof useHostedRoute>[2];
type Thing = Extract<Target, { kind: "thing" }>;

/** The thing's view as the page's own top view, not a hosted one: so what it puts in Roam's bar shows. */
function OwnView({ target, piece, onPiece }: { readonly target: Thing; readonly piece: readonly string[]; readonly onPiece: OnPiece }) {
  const picked = useViewOrder(target, { where: "page", asked: undefined });
  switch (picked.kind) {
    case "loading":
      return null;
    case "view":
      return picked.shown.kind === "thing" ? <Drawn target={target} entry={picked.shown.entry} piece={piece} onPiece={onPiece} /> : null;
    case "settings":
      return <div className={styles.inset}><Settings target={target} /></div>;
    case "failed":
      return <div className={styles.inset}><ErrorLine text={picked.error} /></div>;
    default:
      return <div className={styles.inset}><NotAvailable /></div>;
  }
}

function Drawn({ target, entry, piece, onPiece }: { readonly target: Thing; readonly entry: Extract<Shown, { kind: "thing" }>["entry"]; readonly piece: readonly string[]; readonly onPiece: OnPiece }) {
  const route = useHostedRoute(entry.route, piece, onPiece);
  const { component: View } = entry;
  return (
    <NamedCommandScope name={`view ${entry.id}`}>
      <View workspace={target.workspace} thing={target.thing} route={route} />
    </NamedCommandScope>
  );
}
