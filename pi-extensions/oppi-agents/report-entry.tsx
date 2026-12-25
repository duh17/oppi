// A report in the starter's chat: which session ended, how, and with what words. Roam draws the bubble and its sender line.

import { Button } from "@earendil-works/elanor-react";
import { SessionMention } from "@earendil-works/pi-roam/v1/sessions";
import { useMessages } from "@earendil-works/pi-roam/v1/web";
import { type EntryRendererProps, MessageMention } from "@earendil-works/pi-roam/v1/web/transcript";
import { useState } from "react";
import styles from "./agents.module.css";
import type { Report } from "./contract.ts";
import { messages } from "./messages.ts";
import { State } from "./state.tsx";

/** So much of a long answer shows at first: its session has it whole. */
const FIRST = 800;

export function ReportBody({ entry: { data: { session, name, outcome, note } } }: EntryRendererProps<Report>) {
  const { t } = useMessages(messages);
  const [whole, setWhole] = useState(note.length <= FIRST * 1.5);
  return (
    <div className={styles.section} data-agents-report={outcome}>
      <div className={styles.report}>
        <MessageMention type={SessionMention.name} subject={{ session }} label={name} />
        <State state={outcome} />
      </div>
      <p className={styles.instructions}>{whole ? note : `${note.slice(0, FIRST).toWellFormed().trimEnd()}…`}</p>
      {!whole && <Button className={styles.start} hierarchy="tertiary" density="compact" onClick={() => setWhole(true)}>{t("showAll")}</Button>}
    </div>
  );
}
