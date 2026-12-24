// "Connection": whether a phone reaches this Pi, and only what is next when it doesn't. It looks again by itself while
// something is missing, and asks nothing once all is well.

import { Button, ButtonLink, CodeSnippet, CopyButton, Field, Form, Input, Stack, Text } from "@earendil-works/elanor-react";
import { CheckIcon, ConfirmSheet, ErrorIcon, ErrorLine, type Held, InfoIcon, RowHeading, useAction, useHeld, useMessages, useMessageText, useSheet, WarningIcon } from "@earendil-works/pi-roam/v1/web";
import { type ReactNode, useEffect, useEffectEvent, useState } from "react";
import { messages } from "../phone/messages.ts";
import { byTailscale, type Connection, connectionOf, HELP, troubleOf } from "./connection.ts";
import { type Checked, PhoneAddress, PhonePairing, type Tailscale } from "./contract.ts";
import styles from "./pairing.module.css";

const READ = ["now", "checked"] as const;
const DEVICES = ["devices"] as const;
/** Between two looks while something is missing. */
const AGAIN_MS = 4_000;
type AddressHeld = Held<typeof PhoneAddress, typeof READ>;

/** `onRefused`: this page may not do it, in words: it was opened inside the app. */
export function AddressPart({ onRefused }: { readonly onRefused?: (why: string) => void }) {
  const { t } = useMessages(messages);
  const hold = useHeld(PhoneAddress, {}, READ);
  return (
    <section className={styles.part} data-oppi-connection="">
      <RowHeading>{t("linkTitle")}</RowHeading>
      {hold.kind === "ready" ? <Address held={hold.held} onRefused={onRefused} /> : hold.kind === "loading" ? null : <ErrorLine text={hold.kind === "failed" ? hold.error : hold.why} />}
    </section>
  );
}

function Address({ held, onRefused }: { readonly held: AddressHeld; readonly onRefused: ((why: string) => void) | undefined }) {
  const { t } = useMessages(messages);
  const { now, checked } = held.data;
  const [tailscale, setTailscale] = useState<Tailscale>();
  const [changing, setChanging] = useState(false);
  /** The last try of Tailscale's address beside the one in use. */
  const [beside, setBeside] = useState<Checked>();
  const looks = useAction(held);
  const checks = useAction(held);
  const presses = useAction(held);
  const sheet = useSheet();
  /** The address the question before a change is about; `file`: it is the file's. */
  const [asked, setAsked] = useState<{ readonly url: string; readonly file: boolean }>();
  const { look, check, save, useFile: goBack, otherPort } = held.plain;

  const connection = connectionOf(now, tailscale, checked);
  // Beside an address in use, another by Tailscale is worth a word only when there is one.
  const other = tailscale === undefined || (tailscale.kind === "ready" && tailscale.served?.url === now.url) ? undefined : byTailscale(tailscale, now, beside);
  const going = connection.tone !== "good" || changing;
  const wants = now.url === null ? connection.wants : changing ? other?.wants : undefined;

  /**
   * One look, and the try it leads to. `first`: the address in use is tried once whenever the page opens. Answers whether
   * it came to that: Oppi may be starting anew.
   */
  const turn = useEffectEvent(async (first: boolean): Promise<boolean> => {
    if (document.visibilityState !== "visible") return false;
    const seen = await looks.run((ctx) => look(ctx));
    // Nothing else is final.
    if (seen.kind === "failed" && seen.error === t("ownBrowserOnly")) onRefused?.(seen.error);
    if (seen.kind !== "done") return false;
    setTailscale(seen.value);
    if (checks.pending) return false;
    if (now.url !== null && (first || connection.tone !== "good")) await checks.run((ctx) => check({}, ctx));
    if (wants !== undefined && wants !== now.url) {
      const tried = await checks.run((ctx) => check({ url: wants }, ctx));
      if (tried.kind === "done") setBeside(tried.value);
    }
    return true;
  });
  const [begun, setBegun] = useState(false);
  useEffect(() => {
    if (begun && !going) return;
    let over = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const run = async (first: boolean) => {
      const came = await turn(first);
      if (over) return;
      if (came) setBegun(true);
      timer = setTimeout(() => void run(first && !came), AGAIN_MS);
    };
    if (begun) timer = setTimeout(() => void run(false), AGAIN_MS);
    else void run(true);
    return () => {
      over = true;
      clearTimeout(timer);
    };
  }, [begun, going]);

  const ask = (url: string, file = false) => {
    setAsked({ url, file });
    sheet.open("change", { ended: () => setAsked(undefined) });
  };
  const good = connection.tone === "good";
  return (
    <>
      <Status
        action={
          now.url === null ? null : (
            <>
              <Button data-oppi-check="" hierarchy="secondary" onClick={() => void checks.run((ctx) => check({}, ctx))} pending={checks.pending}>{t("linkCheck")}</Button>
              <Button aria-expanded={changing} data-oppi-change="" hierarchy="secondary" onClick={() => setChanging(!changing)}>{t("linkChange")}</Button>
            </>
          )
        }
        connection={connection}
      >
        {now.url === null ? null : <Text className={styles.muted}>{checked?.url === now.url && checked.result === "here" ? t("linkThrough", now.url, now.port) : t("linkInUse", now.url)}</Text>}
        {now.url !== null && checked?.url === now.url ? <Text className={styles.muted}>{t("linkCheckedAt", checked.at)}</Text> : null}
        {now.from === "file" ? <Text className={styles.muted}>{t("linkFromFile")}</Text> : null}
        {now.from === "page" && now.file !== null && now.file !== now.url ? (
          <>
            <Text className={styles.muted}>{t("linkFromPage", now.file)}</Text>
            <Button className={styles.start} data-oppi-use-file="" density="compact" hierarchy="tertiary" onClick={() => ask(now.file ?? "", true)}>{t("linkUseFile")}</Button>
          </>
        ) : null}
        {now.portTaken ? (
          <Button className={styles.start} data-oppi-other-port="" hierarchy="secondary" onClick={() => void presses.run((ctx) => otherPort(ctx))} pending={presses.pending}>{t("linkOtherPort")}</Button>
        ) : null}
        <ErrorLine text={checks.error ?? presses.error} />
      </Status>
      {good || now.url !== null || tailscale?.kind !== "ready" ? null : <Text className={styles.muted}>{t("linkPhoneToo")}</Text>}
      {now.url !== null && !changing ? null : (
        <div className={styles.ways} data-oppi-ways="">
          {now.url === null || other === undefined ? null : <OtherWay checked={beside} connection={other} onSave={ask} />}
          <OwnAddress held={held} inUse={now.url} onSave={ask} open={now.url !== null} />
        </div>
      )}
      {asked !== undefined && sheet.isOpen("change") ? (
        <Change
          asked={asked}
          before={now.url}
          onClose={sheet.close}
          onConfirm={async (ctx) => {
            await (asked.file ? goBack(ctx) : save({ url: asked.url }, ctx));
            setChanging(false);
          }}
          pages={now.pages}
        />
      ) : null}
    </>
  );
}

const ICONS = { good: CheckIcon, todo: InfoIcon, wait: InfoIcon, bad: WarningIcon } as const;

/** How it stands, what to do about it, and the command and the page that help. */
function Status({ connection, action, children }: { readonly connection: Connection; readonly action?: ReactNode; readonly children?: ReactNode }) {
  const { t } = useMessages(messages);
  const text = useMessageText();
  const { tone, says, next, command, help } = connection;
  const Icon = tone === "bad" && command === undefined ? ErrorIcon : ICONS[tone];
  return (
    <div className={styles.status} data-oppi-status={tone}>
      <span className={styles.sign} data-tone={tone}><Icon /></span>
      <div className={styles.words}>
        <Text aria-live="polite" className={styles.says}>{text(says)}</Text>
        {next === undefined ? null : <Text>{text(next)}</Text>}
        {command === undefined ? null : (
          <>
            <CodeSnippet className={styles.command} data-oppi-command="" fade variant="line">{command}</CodeSnippet>
            <CopyButton className={styles.start} data-oppi-copy="" hierarchy="secondary" value={command}>{t("linkCopy")}</CopyButton>
            <Text className={styles.muted}>{t("linkRun")}</Text>
          </>
        )}
        {help === undefined ? null : (
          <ButtonLink className={styles.start} data-oppi-help={help} hierarchy="secondary" href={HELP[help]} rel="noreferrer" target="_blank">{t("linkHelp")}</ButtonLink>
        )}
        {children}
      </div>
      {action ? <div className={styles.acts}>{action}</div> : null}
    </div>
  );
}

/** Tailscale beside an address in use: a found one can take its place. */
function OtherWay({ connection, checked, onSave }: { readonly connection: Connection; readonly checked: Checked | undefined; readonly onSave: (url: string) => void }) {
  const { t } = useMessages(messages);
  const { wants } = connection;
  if (wants === undefined || checked?.url !== wants || checked.result !== "here") return <Status connection={connection} />;
  return <Found onSave={onSave} url={wants}>{t("linkFound", wants)}</Found>;
}

const Found = ({ url, onSave, children }: { readonly url: string; readonly onSave: (url: string) => void; readonly children: ReactNode }) => {
  const { t } = useMessages(messages);
  return (
    <div className={styles.status} data-oppi-found="">
      <span className={styles.sign} data-tone="good"><CheckIcon /></span>
      <div className={styles.words}><Text aria-live="polite">{children}</Text></div>
      <div className={styles.acts}><Button data-oppi-save="" onClick={() => onSave(url)}>{t("linkSave")}</Button></div>
    </div>
  );
};

/** An address of the person's own: typed, tried, and saved at once when it is the first. */
function OwnAddress({ held, inUse, onSave, open }: { readonly held: AddressHeld; readonly inUse: string | null; readonly onSave: (url: string) => void; readonly open: boolean }) {
  const { t } = useMessages(messages);
  const text = useMessageText();
  const [shown, setShown] = useState(open);
  const [typed, setTyped] = useState("");
  /** The try of what stands in the field. */
  const [tried, setTried] = useState<Checked>();
  const action = useAction(held);
  const { port } = held.data.now;
  if (!shown)
    return (
      <Button className={styles.start} data-oppi-own="" hierarchy="tertiary" onClick={() => setShown(true)}>{t("linkOwn")}</Button>
    );
  const trouble = tried && tried.result !== "here" ? troubleOf(tried, held.data.now) : undefined;
  return (
    <Form
      className={styles.form}
      data-oppi-own-form=""
      onFormSubmit={async () => {
        if (typed.trim() === "" || action.pending) return;
        setTried(undefined);
        const result = await action.run((ctx) => held.plain.check({ url: typed }, ctx));
        if (result.kind === "done") setTried(result.value);
      }}
    >
      <Field.Root name="address">
        <Field.Label>{t("linkOwnLabel")}</Field.Label>
        <Field.Description>{t("linkOwnText", port)}</Field.Description>
        <Stack direction="row" gap="small">
          <Input
            autoCapitalize="none"
            autoComplete="off"
            autoFocus={!open}
            className={styles.grow}
            data-oppi-address=""
            inputMode="url"
            onChange={(event) => {
              setTyped(event.currentTarget.value);
              setTried(undefined);
            }}
            placeholder={t("linkPlace")}
            spellCheck={false}
            value={typed}
          />
          <Button data-oppi-try="" disabled={typed.trim() === ""} hierarchy="secondary" pending={action.pending} type="submit">{t("linkCheck")}</Button>
        </Stack>
        <ErrorLine text={action.error} />
      </Field.Root>
      {trouble === undefined ? null : (
        <div aria-live="polite" className={styles.words} data-oppi-trouble={tried?.result}>
          <Text className={styles.negative}>{text(trouble.says)}</Text>
          {trouble.next === undefined ? null : <Text>{text(trouble.next)}</Text>}
        </div>
      )}
      {tried?.result !== "here" ? null : tried.url === inUse ? <Text>{t("linkSame")}</Text> : inUse === null ? null : <Found onSave={onSave} url={tried.url}>{t("linkFound", tried.url)}</Found>}
    </Form>
  );
}

/** The question before the address changes: which devices go by the old one, and what becomes of them. */
function Change({ asked, before, pages, onClose, onConfirm }: { readonly asked: { readonly url: string }; readonly before: string | null; readonly pages: boolean; readonly onClose: () => void; readonly onConfirm: Parameters<typeof ConfirmSheet>[0]["onConfirm"] }) {
  const { t } = useMessages(messages);
  const hold = useHeld(PhonePairing, {}, DEVICES);
  const names = hold.kind === "ready" ? (hold.held.data.devices ?? []).map(({ name }) => `“${name}”`) : [];
  const listed = new Intl.ListFormat(document.documentElement.lang || undefined).format(names);
  return (
    <ConfirmSheet
      act={t("linkSave")}
      danger={false}
      data={{ "data-oppi-change-ask": "" }}
      onClose={onClose}
      onConfirm={onConfirm}
      text={
        <span className={styles.words}>
          <span>{t("linkSaveText", asked.url)}</span>
          {before === null || names.length === 0 ? null : <span data-oppi-keeps="">{t(names.length === 1 ? "linkSaveKeepsOne" : "linkSaveKeeps", listed, before)}</span>}
          {pages ? <span>{t("linkSavePages")}</span> : null}
        </span>
      }
      title={t("linkSaveAsk")}
    />
  );
}
