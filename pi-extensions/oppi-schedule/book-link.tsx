// The way back from a schedule to all of them. The list itself stands in Roam's own sidebar: it is a thing in Global.

import { ButtonLink } from "@earendil-works/elanor-react";
import { PI_WORKSPACE } from "@earendil-works/pi-roam/v1";
import { ArrowBackIcon, useLinks, useMessages, useThings, useWorkspace } from "@earendil-works/pi-roam/v1/web";
import { SchedulesKind } from "./contract.ts";
import { messages } from "./messages.ts";

const INFO = ["info"] as const;

function useBook() {
  const pi = useWorkspace(PI_WORKSPACE, INFO);
  const list = useThings(PI_WORKSPACE, { kind: SchedulesKind });
  const thing = list.kind === "ready" ? list.rows[0]?.thing : undefined;
  // An address names Global by its id.
  return pi.kind === "ready" && thing ? ({ kind: "thing", workspace: pi.held.data.info.workspace, thing } as const) : undefined;
}

export function BookLink() {
  const { t } = useMessages(messages);
  const links = useLinks();
  const book = useBook();
  if (book === undefined) return null;
  return <div><ButtonLink hierarchy="tertiary" density="compact" iconStart={<ArrowBackIcon />} href={links.href(book)}>{t("all")}</ButtonLink></div>;
}
