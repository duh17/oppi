// "Phones and iPads": who waits for a yes, and who is paired. A name is the device's own word until the owner gives another.

import { announce, Button, IconButton, Input, Text } from "@earendil-works/elanor-react";
import type { Context } from "@earendil-works/pi-roam/v1";
import { ConfirmPopover, EditIcon, ErrorLine, type Held, RowHeading, RowList, RowNote, useAction, useHeld, useMessages, WarningIcon } from "@earendil-works/pi-roam/v1/web";
import { useRef, useState } from "react";
import { messages } from "../phone/messages.ts";
import { type Device, PhonePairing, type Waiting } from "./contract.ts";
import styles from "./pairing.module.css";
import { PhoneIcon } from "./phone-icon.tsx";

const READ = ["devices", "waiting"] as const;
type DevicesHeld = Held<typeof PhonePairing, typeof READ>;
/** What answering takes: the card in a chat reads other members beside it. */
type AnsweringHeld = Pick<DevicesHeld, "plain"> & NonNullable<Parameters<typeof useAction>[0]>;

export function DevicesPart() {
  const { t } = useMessages(messages);
  const hold = useHeld(PhonePairing, {}, READ);
  const part = useRef<HTMLElement>(null);
  const devices = hold.kind === "ready" ? hold.held.data.devices : null;
  return (
    <section className={styles.part} data-oppi-devices="" ref={part} tabIndex={-1}>
      <RowHeading>{t("devicesTitle")}</RowHeading>
      {hold.kind === "ready" ? (
        <>
          {hold.held.data.waiting.map((its) => <Waits held={hold.held} its={its} key={its.approval} />)}
          {devices === null ? null : devices.length === 0 ? (
            <RowNote>{t("devicesNone")}</RowNote>
          ) : (
            <>
              <RowList>
                {devices.map((its) => <Paired held={hold.held} its={its} key={its.device} onGone={(name) => {
                  part.current?.focus();
                  if (part.current) announce(t("deviceUnpaired", name), part.current);
                }} />)}
              </RowList>
              <RowNote>{t("devicesNote")}</RowNote>
            </>
          )}
        </>
      ) : hold.kind === "loading" ? null : (
        <ErrorLine text={hold.kind === "failed" ? hold.error : hold.why} />
      )}
    </section>
  );
}

/** One that waits, and when to say yes. The answer goes to its request in Roam's Inbox, whichever is answered first. */
export function Waits({ held, its }: { readonly held: AnsweringHeld; readonly its: Waiting }) {
  const { t } = useMessages(messages);
  const action = useAction(held);
  const answer = (yes: boolean) => void action.run((ctx) => held.plain.answer({ approval: its.approval, yes }, ctx));
  return (
    <div className={styles.status} data-oppi-waiting={its.name} role="group" aria-label={t("deviceWants", its.name)}>
      <span className={styles.sign} data-tone="bad"><WarningIcon /></span>
      <div className={styles.words}>
        <Text aria-live="polite" className={styles.says}>{t("deviceWants", its.name)}</Text>
        <Text className={styles.muted}>{[its.from, t("deviceCode", its.code)].filter(Boolean).join(" · ")}</Text>
        <Text>{its.showsCode ? t("deviceCompare", its.code) : t("deviceWaits")}</Text>
        <ErrorLine text={action.error} />
      </div>
      <div className={styles.acts}>
        <Button data-oppi-yes="" disabled={action.pending} hierarchy="secondary" onClick={() => answer(true)}>{t("deviceYes")}</Button>
        <Button data-oppi-no="" disabled={action.pending} hierarchy="secondary" onClick={() => answer(false)}>{t("deviceNo")}</Button>
      </div>
    </div>
  );
}

function Paired({ held, its, onGone }: { readonly held: DevicesHeld; readonly its: Device; readonly onGone: (name: string) => void }) {
  const { t } = useMessages(messages);
  const { device, name } = its;
  const action = useAction(held);
  const [typed, setTyped] = useState<string>();
  const facts = `${its.used === null ? t("deviceNow") : t("deviceUsed", its.used)} · ${t("deviceSince", its.at)}`;
  if (typed !== undefined) {
    const save = async () => {
      const result = await action.run((ctx) => held.plain.rename({ device, name: typed }, ctx));
      if (result.kind === "done") setTyped(undefined);
    };
    return (
      <li className={styles.rename}>
        <form
          className={styles.renameForm}
          onSubmit={(event) => {
            event.preventDefault();
            void save();
          }}
        >
          <Input
            aria-label={t("deviceName")}
            autoComplete="off"
            autoFocus
            className={styles.grow}
            data-oppi-name=""
            maxLength={64}
            onChange={(event) => setTyped(event.currentTarget.value)}
            onFocus={(event) => event.currentTarget.select()}
            onKeyDown={(event) => {
              if (event.key === "Escape") setTyped(undefined);
            }}
            value={typed}
          />
          <Button hierarchy="secondary" pending={action.pending} type="submit">{t("save")}</Button>
          <Button hierarchy="tertiary" onClick={() => setTyped(undefined)}>{t("cancel")}</Button>
        </form>
        <Text className={styles.muted}>{t("deviceNameHint")}</Text>
        <ErrorLine text={action.error} />
      </li>
    );
  }
  // Not Roam's row: on a phone's width that gives the words so much room that nothing is left for two buttons.
  return (
    <li className={styles.device} data-oppi-device={name}>
      <span className={styles.sign}><PhoneIcon /></span>
      <div className={styles.words}>
        <Text>{name}</Text>
        <Text className={styles.muted}>{facts}</Text>
      </div>
      <IconButton aria-label={t("deviceRenameOne", name)} data-oppi-rename="" density="default" onClick={() => setTyped(name)} title={t("deviceRename")}><EditIcon /></IconButton>
      <ConfirmPopover
        act={t("deviceUnpair")}
        data={{ "data-oppi-unpair-ask": "" }}
        onConfirm={async (ctx: Context) => {
          await held.plain.unpair({ device }, ctx);
          onGone(name);
        }}
        text={t("deviceUnpairText")}
        title={t("deviceUnpairAsk", name)}
        trigger={<Button aria-label={t("deviceUnpairOne", name)} data-oppi-unpair="" hierarchy="secondary">{t("deviceUnpair")}</Button>}
      />
    </li>
  );
}
