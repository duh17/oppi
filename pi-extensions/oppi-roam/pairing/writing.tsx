// "Write for the phone": the switch, with what agents are told in view.

import { ErrorLine, type Held, RowHeading, RowList, RowNote, SwitchRow, useAction, useHeld, useMessages } from "@earendil-works/pi-roam/v1/web";
import { messages } from "../phone/messages.ts";
import { WRITING_GUIDE } from "../phone/writing-guide.ts";
import { PhoneWriting } from "./contract.ts";
import styles from "./pairing.module.css";

const READ = ["on"] as const;

export function WritingPart() {
  const { t } = useMessages(messages);
  const hold = useHeld(PhoneWriting, {}, READ);
  return (
    <section className={styles.part} data-oppi-writing="">
      <RowHeading>{t("writingTitle")}</RowHeading>
      {hold.kind === "ready" ? <Writing held={hold.held} /> : hold.kind === "loading" ? null : <ErrorLine text={hold.kind === "failed" ? hold.error : hold.why} />}
      <RowNote>{t("writingText")}</RowNote>
      <pre className={styles.told} data-oppi-told="" lang="en">{WRITING_GUIDE}</pre>
    </section>
  );
}

function Writing({ held }: { readonly held: Held<typeof PhoneWriting, typeof READ> }) {
  const { t } = useMessages(messages);
  const action = useAction(held);
  return (
    <>
      <RowList>
        <SwitchRow
          checked={held.data.on}
          data={{ "data-oppi-writing-switch": "" }}
          description={t("writingWhat")}
          disabled={action.pending}
          label={t("writingSwitch")}
          onChange={(on) => void action.run((ctx) => held.plain.choose({ on }, ctx))}
        />
      </RowList>
      <ErrorLine text={action.error} />
    </>
  );
}
