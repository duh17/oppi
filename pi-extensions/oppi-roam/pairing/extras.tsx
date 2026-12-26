// "Extras": the parts of this plugin that do something for more than the phone, each off until the owner ticks it.

import { ErrorLine, type Held, RowHeading, RowList, RowNote, SwitchRow, useAction, useHeld, useMessages } from "@earendil-works/pi-roam/v1/web";
import { messages } from "../phone/messages.ts";
import { PhoneExtras } from "./contract.ts";
import styles from "./pairing.module.css";

const READ = ["questions", "icons", "mcpViews"] as const;
const FILES = { questions: "oppi.mobile.json", icons: "oppi.mobile.icons.json", mcpViews: "oppi.mobile.json" } as const;
const LABELS = { questions: "extrasQuestions", icons: "extrasIcons", mcpViews: "extrasMcpViews" } as const;
const WHAT = { questions: "extrasQuestionsWhat", icons: "extrasIconsWhat", mcpViews: "extrasMcpViewsWhat" } as const;

export function ExtrasPart() {
  const { t } = useMessages(messages);
  const hold = useHeld(PhoneExtras, {}, READ);
  return (
    <section className={styles.part} data-oppi-extras="">
      <RowHeading>{t("extrasTitle")}</RowHeading>
      {hold.kind === "ready" ? <Extras held={hold.held} /> : hold.kind === "loading" ? null : <ErrorLine text={hold.kind === "failed" ? hold.error : hold.why} />}
    </section>
  );
}

function Extras({ held }: { readonly held: Held<typeof PhoneExtras, typeof READ> }) {
  const { t } = useMessages(messages);
  const action = useAction(held);
  return (
    <>
      <RowList>
        {READ.map((name) => {
          const { on, from, file } = held.data[name];
          const what = t(WHAT[name]);
          return (
            <SwitchRow
              checked={on}
              data={{ "data-oppi-extra": name }}
              description={file === null ? what : <>{what}<br />{t(from === "file" ? "extrasFromFile" : "extrasOverFile", FILES[name], file)}</>}
              disabled={action.pending}
              key={name}
              label={t(LABELS[name])}
              onChange={(on) => void action.run((ctx) => held.plain.choose({ name, on }, ctx))}
            />
          );
        })}
      </RowList>
      <RowNote>{t("extrasKept")}</RowNote>
      <ErrorLine text={action.error} />
    </>
  );
}
