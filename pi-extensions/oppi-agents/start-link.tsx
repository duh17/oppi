// The way from Roam's start screen to the agents, with the project chosen there. A link only: a part of that screen can't
// change how its session is made.

import { ButtonLink } from "@earendil-works/elanor-react";
import { PI_WORKSPACE } from "@earendil-works/pi-roam/v1";
import { useLinks, useMessages, useThings, useWorkspace } from "@earendil-works/pi-roam/v1/web";
import type { ComposerButtonProps } from "@earendil-works/pi-roam/v1/web/transcript";
import styles from "./agents.module.css";
import { AgentsKind } from "./contract.ts";
import { messages } from "./messages.ts";
import { PLACE } from "./place.ts";

const INFO = ["info"] as const;

export function StartLink({ where }: ComposerButtonProps) {
  // Nothing under a session's own box, and nothing held for it.
  return where.session === undefined ? <ToAgents from={where.workspace} /> : null;
}

function ToAgents({ from }: { readonly from: ComposerButtonProps["where"]["workspace"] }) {
  const { t } = useMessages(messages);
  const links = useLinks();
  const pi = useWorkspace(PI_WORKSPACE, INFO);
  const list = useThings(PI_WORKSPACE, { kind: AgentsKind });
  const thing = list.kind === "ready" ? list.rows[0]?.thing : undefined;
  if (pi.kind !== "ready" || thing === undefined) return null;
  // An address names Global by its id, and on the start screen Global is "without a project".
  const { workspace } = pi.held.data.info;
  const piece = PLACE.format(from === workspace || from === PI_WORKSPACE ? {} : { project: from });
  return <ButtonLink className={styles.quiet} hierarchy="tertiary" href={links.href({ kind: "thing", workspace, thing }, { kind: "piece", piece })} data-agents-start="">{t("startWith")}</ButtonLink>;
}
