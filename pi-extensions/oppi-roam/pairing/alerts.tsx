// "Alerts": off until the owner turns them on here or names a relay in the file.

import { Button, Field, Form, Input, Stack } from "@earendil-works/elanor-react";
import { ErrorLine, type Held, RowHeading, RowList, RowNote, SwitchRow, useAction, useHeld, useMessages } from "@earendil-works/pi-roam/v1/web";
import { useState } from "react";
import { messages } from "../phone/messages.ts";
import { OPPI_RELAY, PhoneAlerts } from "./contract.ts";
import styles from "./pairing.module.css";

const READ = ["relay", "from", "file", "last"] as const;
type AlertsHeld = Held<typeof PhoneAlerts, typeof READ>;

export function AlertsPart() {
  const { t } = useMessages(messages);
  const hold = useHeld(PhoneAlerts, {}, READ);
  return (
    <section className={styles.part} data-oppi-alerts="">
      <RowHeading>{t("alertsTitle")}</RowHeading>
      {hold.kind === "ready" ? <Alerts held={hold.held} /> : hold.kind === "loading" ? null : <ErrorLine text={hold.kind === "failed" ? hold.error : hold.why} />}
    </section>
  );
}

function Alerts({ held }: { readonly held: AlertsHeld }) {
  const { t } = useMessages(messages);
  const { relay, from, file, last } = held.data;
  const { choose, useFile: goBack } = held.plain;
  const action = useAction(held);
  const [typed, setTyped] = useState<string>();
  const differs = from === "page" && file !== null;
  return (
    <>
      <RowList>
        <SwitchRow
          checked={relay !== null}
          data={{ "data-oppi-alerts-switch": "" }}
          description={t("alertsWhat")}
          disabled={action.pending}
          label={t("alertsSwitch")}
          onChange={(on) => void action.run((ctx) => choose({ relay: on ? (last ?? file ?? OPPI_RELAY) : null }, ctx))}
        />
      </RowList>
      {relay === null ? null : <RowNote>{`${t("alertsThrough", relay)}${from === "file" ? ` ${t("alertsFromFile")}` : ""}`}</RowNote>}
      {differs ? (
        <RowNote data={{ "data-oppi-alerts-differs": "" }} end={<Button data-oppi-alerts-file="" density="compact" hierarchy="tertiary" onClick={() => void action.run((ctx) => goBack(ctx))}>{t("alertsUseFile")}</Button>}>
          {relay === null ? t("alertsOffOverFile", file) : t("alertsOverFile", file)}
        </RowNote>
      ) : null}
      {relay === null ? null : <RowNote>{t("alertsNext")}</RowNote>}
      {typed === undefined ? (
        <Button className={styles.start} data-oppi-own-relay="" hierarchy="tertiary" onClick={() => setTyped("")}>{t("alertsOwn")}</Button>
      ) : (
        <Form
          className={styles.form}
          onFormSubmit={async () => {
            const result = await action.run((ctx) => choose({ relay: typed }, ctx));
            if (result.kind === "done") setTyped(undefined);
          }}
        >
          <Field.Root name="relay">
            <Field.Label>{t("alertsOwnLabel")}</Field.Label>
            <Field.Description>{t("alertsOwnText")}</Field.Description>
            <Stack direction="row" gap="small">
              <Input autoCapitalize="none" autoComplete="off" autoFocus className={styles.grow} data-oppi-relay="" inputMode="url" onChange={(event) => setTyped(event.currentTarget.value)} placeholder={t("alertsPlace")} spellCheck={false} value={typed} />
              <Button disabled={typed.trim() === ""} hierarchy="secondary" pending={action.pending} type="submit">{t("save")}</Button>
              <Button hierarchy="tertiary" onClick={() => setTyped(undefined)}>{t("cancel")}</Button>
            </Stack>
          </Field.Root>
        </Form>
      )}
      <ErrorLine text={action.error} />
    </>
  );
}
