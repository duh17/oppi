// "Open in Oppi…": a thing or a chat of Roam's own page as a link into the app, to scan or to copy. In the menu of its row
// in the sidebar, and in the command menu for the one the page shows. Only for whom such a link works (`PhoneLinks`).

import { CopyButton, Text } from "@earendil-works/elanor-react";
import { contribute, type FacetHost, type FacetSelf, type PiRoamPrincipal, type ThingId, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { type Command, command, NotAvailable, pageHold, type RouteShape, SheetFrame, useCommand, useHeld, useMessages, usePageView, useTargetNames } from "@earendil-works/pi-roam/v1/web";
import { CodingRailActions, type RailAction } from "@earendil-works/pi-roam/v1/web/coding";
import { type ModalRouteProps, modalRouteView, openModalRoute } from "@earendil-works/pi-roam/v1/web/kit";
import { chatLink, thingLink } from "../phone/link-to.ts";
import { messages } from "../phone/messages.ts";
import { oppiMobile } from "../plugin.ts";
import { PhoneLinks } from "./contract.ts";
import { Scan } from "./pair.tsx";
import styles from "./pairing.module.css";
import { PhoneIcon } from "./phone-icon.tsx";

type Shown = { readonly kind: "thing" | "chat"; readonly id: string };
const Sheet = oppiMobile.modalRoute("open-in");
const route: RouteShape<Shown | undefined> = {
  parse: ([kind, id, ...inner]) => (id !== undefined && (kind === "thing" || kind === "chat") ? { value: { kind, id }, inner } : undefined),
  format: (shown) => (shown === undefined ? [] : [shown.kind, shown.id]),
};
const open = (shown: Shown) => openModalRoute(Sheet, route.format(shown));

const OpenIn: Command = { id: oppiMobile.id("open-in"), title: messages.message("openIn"), icon: PhoneIcon };
const OpenInRow: RailAction = {
  id: OpenIn.id,
  title: OpenIn.title,
  icon: PhoneIcon,
  // After Share.
  order: 70,
  appliesTo: (row) => (row.kind === "thing" ? row.letIn : row.workspaceKind === SessionWorkspace.name && row.presence.kind === "present"),
  run: async (row) => open(row.kind === "thing" ? { kind: "thing", id: row.thing } : { kind: "chat", id: row.workspace }),
};

export function openInOppi(host: FacetHost<PiRoamPrincipal>, self: FacetSelf): void {
  modalRouteView(self, { id: Sheet, component: OpenInSheet, route });
  command(self, OpenIn);
  pageHold(self, OpenHere);
  contribute(host, oppiMobile.id("open-in"), (own) => {
    const { server } = own.get(PhoneLinks, {});
    const given = own.writable<readonly RailAction[]>([]);
    own.contribute(CodingRailActions, given);
    own.on(server, ({ value }) => given.set(value === null ? [] : [OpenInRow]));
  });
}

/** The thing or the chat the page shows; a thing open beside its chat, as the coding app's address names it, before the chat. */
function shownOn(page: ReturnType<typeof usePageView>): Shown | undefined {
  if (page.kind !== "app" && page.kind !== "target") return undefined;
  const { target } = page;
  if (target?.kind === "thing") return { kind: "thing", id: target.thing };
  if (target?.kind !== "workspace" || page.path.at(-1)?.kind !== SessionWorkspace.name) return undefined;
  const [beside, thing] = page.kind === "app" ? page.piece : [];
  return beside === "~thing" && thing !== undefined ? { kind: "thing", id: thing } : { kind: "chat", id: target.workspace };
}

const SERVER = ["server"] as const;

/** Offers the command for what the page shows. */
function OpenHere() {
  const shown = shownOn(usePageView());
  const hold = useHeld(PhoneLinks, {}, SERVER);
  const works = hold.kind === "ready" && hold.held.data.server !== null;
  useCommand(OpenIn, works && shown !== undefined ? () => open(shown) : undefined);
  return null;
}

/** Large enough for a phone at arm's length: a link has far fewer squares than an invite. */
const CODE_PX = 240;

function OpenInSheet({ route: { value: shown }, close }: ModalRouteProps<Shown | undefined>) {
  const { t } = useMessages(messages);
  const hold = useHeld(PhoneLinks, {}, SERVER);
  const { loading, things, workspaces } = useTargetNames(
    shown === undefined ? {} : shown.kind === "thing" ? { things: [shown.id as ThingId] } : { workspaces: [shown.id as WorkspaceId] },
  );
  const found = shown && (shown.kind === "thing" ? things.get(shown.id as ThingId) : workspaces.get(shown.id as WorkspaceId));
  const server = hold.kind === "ready" ? hold.held.data.server : null;
  const inside = () => {
    if (hold.kind === "loading" || loading) return null;
    if (server === null || shown === undefined || found === undefined) return <NotAvailable />;
    const link = (shown.kind === "thing" ? thingLink : chatLink)(shown.id, server);
    return (
      <div className={styles.openIn} data-oppi-open-in={link}>
        <Scan label={t("openInCode")} text={link} wanted={CODE_PX} />
        <Text>{t("openInHow")}</Text>
        <Text className={styles.muted}>{t("openInWho")}</Text>
        <CopyButton data-oppi-link="" hierarchy="secondary" value={link}>{t("openInCopy")}</CopyButton>
      </div>
    );
  };
  return <SheetFrame onClose={close} title={server !== null && found?.name ? t("openInOne", found.name) : t("openInTitle")}>{inside()}</SheetFrame>;
}
