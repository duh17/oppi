// A report in the starter's chat: which session ended, how, and with what words. Roam draws the bubble and its sender line.

import { imageLinks, Markdown, type MarkdownHeadingProps } from "@earendil-works/elanor-markdown/react";
import { Button, Heading } from "@earendil-works/elanor-react";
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

/** A heading of the answer is none of the chat's: all are as small as the text allows. */
const AnswerHeading = ({ depth, children }: MarkdownHeadingProps) => <Heading level={Math.min(depth + 1, 6) as 2 | 3 | 4 | 5 | 6} size={6}>{children}</Heading>;
/**
 * As Roam draws an agent's answer, in 1.11.0 with the asterisks of bold and italic words. The words are another agent's: Elanor shows HTML as text and makes links of web and mail
 * addresses alone, and with `imageLinks` a picture is a link too, so nothing is loaded before somebody presses it.
 */
const COMPONENTS = { ...imageLinks, heading: AnswerHeading };

export function ReportBody({ entry: { data: { session, name, outcome, note } } }: EntryRendererProps<Report>) {
  const { t } = useMessages(messages);
  const [whole, setWhole] = useState(note.length <= FIRST * 1.5);
  const words = whole ? note : `${note.slice(0, FIRST).toWellFormed().trimEnd()}…`;
  return (
    <div className={styles.section} data-agents-report={outcome}>
      <div className={styles.report}>
        <MessageMention type={SessionMention.name} subject={{ session }} label={name} />
        <State state={outcome} />
      </div>
      {/* Only an answer is written as Markdown: an error stays as it came. */}
      {outcome === "done" ? <div className={styles.answer} data-agents-answer=""><Markdown breaks components={COMPONENTS} text={words} /></div> : <p className={styles.instructions}>{words}</p>}
      {!whole && <Button className={styles.start} hierarchy="tertiary" density="compact" onClick={() => setWhole(true)}>{t("showAll")}</Button>}
    </div>
  );
}
