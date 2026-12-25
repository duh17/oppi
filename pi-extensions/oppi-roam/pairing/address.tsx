// "Connection": whether a phone reaches this Pi, and only what is next when it doesn't. It looks again by itself while
// something is missing, and asks nothing once all is well.

import { Button, ButtonLink, CodeSnippet, CopyButton, Field, Form, Input, Stack, Text } from "@earendil-works/elanor-react";
import { CheckIcon, ConfirmSheet, ErrorIcon, ErrorLine, type Held, InfoIcon, RowHeading, useAction, useHeld, useMessages, useMessageText, useSheet, WarningIcon } from "@earendil-works/pi-roam/v1/web";
import { type ReactNode, useEffect, useEffectEvent, useRef, useState } from "react";
import { messages } from "../phone/messages.ts";
import { byTailscale, type Connection, connectionOf, HELP, isOnlyHere, openWords, troubleOf } from "./connection.ts";
import { type Checked, PhoneAddress, PhonePairing, type Tailscale } from "./contract.ts";
import styles from "./pairing.module.css";

const READ = ["now", "checked"] as const;
const DEVICES = ["devices"] as const;
/** Between two looks while something is missing. */
const AGAIN_MS = 4_000;
type AddressHeld = Held<typeof PhoneAddress, typeof READ>;

type PartProps = {
  /** Told once the server answered this page: why it may not do it, as when it was opened inside the app, or undefined. */
  readonly onAnswer: (refused: string | undefined) => void;
  /** In a chat's card: nothing shows while all is well, but that it is well again. */
  readonly card?: boolean;
  /** Told whether something is wrong with the address in use. */
  readonly onBroken?: (broken: boolean) => void;
};

export function AddressPart({ onAnswer, card = false, onBroken = () => {} }: PartProps) {
  const { t } = useMessages(messages);
  const hold = useHeld(PhoneAddress, {}, READ);
  return (
    <section className={styles.part} data-oppi-connection="">
      {card ? null : <RowHeading>{t("linkTitle")}</RowHeading>}
      {hold.kind === "ready" ? <Address card={card} held={hold.held} onAnswer={onAnswer} onBroken={onBroken} /> : hold.kind === "loading" ? null : <ErrorLine text={hold.kind === "failed" ? hold.error : hold.why} />}
    </section>
  );
}

function Address({ held, onAnswer, card, onBroken }: Required<PartProps> & { readonly held: AddressHeld }) {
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
  // One on offer is tried on: only an address that led here just now can be saved.
  const wants = now.url === null ? connection.wants : changing ? (other?.wants ?? other?.use) : undefined;

  // Only who was shown the missing command here, and then ran it, is setting up now: that address is taken by itself. Of one
  // that was there already nobody knows whether it was left behind on purpose.
  const settingUp = useRef(false);
  /** The address in use as it is now, also for a turn that began before. */
  const inUse = useRef(now.url);
  inUse.current = now.url;
  useEffect(() => {
    if (now.url !== null) settingUp.current = false;
  }, [now.url]);

  /**
   * One look, and the try it leads to. `first`: the address in use is tried once whenever the page opens. Answers whether
   * it came to that: Oppi may be starting anew.
   */
  const turn = useEffectEvent(async (first: boolean): Promise<boolean> => {
    if (document.visibilityState !== "visible") return false;
    const seen = await looks.run((ctx) => look(ctx));
    // Nothing else is final.
    if (seen.kind === "failed" && seen.error === t("ownBrowserOnly")) onAnswer(seen.error);
    if (seen.kind !== "done") return false;
    onAnswer(undefined);
    setTailscale(seen.value);
    // By what was seen just now: what stands on a page nobody looked at for a while is old.
    const { kind, served, offer } = seen.value;
    if (inUse.current === null && !now.portTaken && kind === "ready" && served === undefined && offer !== undefined) settingUp.current = true;
    if (checks.pending) return false;
    if (now.url !== null && (first || connection.tone !== "good")) await checks.run((ctx) => check({}, ctx));
    const target = wants ?? (now.url === null && settingUp.current ? connection.use : undefined);
    if (target !== undefined && target !== now.url) {
      const tried = await checks.run((ctx) => check({ url: target, take: now.url === null && settingUp.current }, ctx));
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
  const broken = connection.tone === "bad" && now.url !== null;
  /** It was broken while this was on the screen. */
  const [was, setWas] = useState(false);
  const tell = useEffectEvent(onBroken);
  useEffect(() => {
    tell(broken);
    if (broken) setWas(true);
  }, [broken]);
  if (card && !changing && (good || (connection.tone === "wait" && now.url !== null)))
    return good && was ? <Status connection={{ tone: "good", says: messages.message("linkAgain") }} /> : null;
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
        {now.url !== null || connection.use === undefined ? null : <UseButton onUse={(url) => void checks.run((ctx) => check({ url, take: true }, ctx))} pending={checks.pending} url={connection.use} />}
        {connection.open === undefined ? null : <SaveOpen onSave={ask} url={connection.open} />}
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
  const url = connection.use ?? connection.wants;
  if (url === undefined || checked?.url !== url || checked.result !== "here") return <Status connection={connection} />;
  return <Found onSave={onSave} url={url}>{t("linkFound", url)}</Found>;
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

/** The press that takes a first address nobody was just setting up. It is tried once more. */
function UseButton({ url, onUse, pending }: { readonly url: string; readonly onUse: (url: string) => void; readonly pending: boolean }) {
  const { t } = useMessages(messages);
  return <Button className={styles.start} data-oppi-use="" onClick={() => onUse(url)} pending={pending}>{t("linkUse")}</Button>;
}

/** The press that takes a first address the whole internet reaches. */
function SaveOpen({ url, onSave }: { readonly url: string; readonly onSave: (url: string) => void }) {
  const { t } = useMessages(messages);
  return <Button className={styles.start} data-oppi-save-open="" hierarchy="secondary" onClick={() => onSave(url)}>{t("linkSaveOpen")}</Button>;
}

/** An address of the person's own: typed, tried, and saved at once when it is the first, unless the whole internet reaches it. */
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
  // One that works here alone is no address for a phone, though it leads to this Pi.
  const onlyHere = tried?.result === "here" && isOnlyHere(tried.url);
  const trouble = onlyHere ? { says: messages.message("linkOnlyHere", tried.url), next: messages.message("linkOnlyHereNext") } : tried && tried.result !== "here" ? troubleOf(tried, held.data.now) : undefined;
  return (
    <Form
      className={styles.form}
      data-oppi-own-form=""
      onFormSubmit={async () => {
        if (typed.trim() === "" || action.pending) return;
        setTried(undefined);
        const result = await action.run((ctx) => held.plain.check({ url: typed, take: true }, ctx));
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
      {tried?.result !== "here" || onlyHere ? null : inUse === null && tried.open ? (
        <div className={styles.words} data-oppi-open="">
          <Text aria-live="polite">{text(openWords(tried).says)}</Text>
          {tried.open === "unknown" ? <Text>{t("linkFunnelUnknownNext")}</Text> : null}
          <SaveOpen onSave={onSave} url={tried.url} />
        </div>
      ) : tried.url === inUse ? <Text>{t("linkSame")}</Text> : inUse === null ? null : <Found onSave={onSave} url={tried.url}>{t("linkFound", tried.url)}</Found>}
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
