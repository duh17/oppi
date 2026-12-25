// How a session stands or ended: an icon and a word, in the colours Roam's other lists have for the same.

import { ArchiveIcon, ErrorIcon, InboxIcon, PublishedWithChangesIcon, StopCircleIcon, TaskAltIcon, useMessages } from "@earendil-works/pi-roam/v1/web";
import styles from "./agents.module.css";
import type { Outcome, WorkState } from "./contract.ts";
import { messages } from "./messages.ts";

const LOOKS = {
  working: [PublishedWithChangesIcon, "working", ""], needsYou: [InboxIcon, "needsYou", styles.needsYou], failed: [ErrorIcon, "failed", styles.failed], cutOff: [ErrorIcon, "cutOff", styles.failed],
  stopped: [StopCircleIcon, "stopped", ""], done: [TaskAltIcon, "done", styles.done], gone: [ArchiveIcon, "putAway", ""],
} as const;

export function State({ state }: { readonly state: WorkState | Outcome }) {
  const { t } = useMessages(messages);
  const [Icon, word, colour] = LOOKS[state];
  return <span className={`${styles.state} ${colour}`}><Icon aria-hidden="true" />{t(word)}</span>;
}
