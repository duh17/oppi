// The form of an agent's question on Roam's page, in the Inbox and, compact, in a transcript. Roam draws who asks and the
// headline above it. A tap marks, Send sends. Files are read through Roam's Files as the person who looks, and drawn only
// when their bytes are the ones the agent asked about.

import { Markdown, type MarkdownLinkProps, markdownComponents } from "@earendil-works/elanor-markdown/react";
import { Button, Checkbox, Field, Fieldset, Form, ImageViewer, type ImageViewerHandle, type ImageViewerItem, Notice, Radio, SelectionControlAndLabel, Stack, Text, TextArea } from "@earendil-works/elanor-react";
import { type Context, type RequestId, type SessionId, withAbortSignal } from "@earendil-works/pi-roam/v1";
import { type RequestFormProps, useAction, useHeld, useMessages } from "@earendil-works/pi-roam/v1/web";
import { FileLinks, useFileLink } from "@earendil-works/pi-roam/v1/web/files";
import { Marked } from "marked";
import { type ReactNode, useEffect, useMemo, useState } from "react";
import { messages } from "../phone/messages.ts";
import styles from "./ask.module.css";
import { aboutFile, type AskAnswer, AskedFiles, type AskFile, type AskInput, type AskOption, type AskQuestion, isAnswered, kindOf, nameOf, type OneAnswer, pickedFiles } from "./contract.ts";
import { READING, safeMarkdown } from "./markdown.ts";

type Props = RequestFormProps<AskInput, AskAnswer>;

/** The longest context a transcript's card shows; a longer one waits behind Open. */
const SHORT_CONTEXT = 200;
const SHORT_OPTIONS = 3;
const NOTHING: OneAnswer = { picked: [] };

/** Whether a transcript's card can hold all of it, answers too. */
const isShort = ({ questions: [one, ...more] }: AskInput) =>
  more.length === 0 && one !== undefined && (one.context ?? "").length <= SHORT_CONTEXT && one.options.length > 0 && one.options.length <= SHORT_OPTIONS && !one.options.some(({ file }) => file);

export function AskForm({ request, session, input, compact, openSheet, mine, draft, setDraft, canAnswer, refreshing, pending, failed, answer, decline }: Props) {
  const { t } = useMessages(messages);
  const { questions } = input;
  const hasFiles = questions.some(({ options }) => options.some(({ file }) => file));
  const files = useHeld(AskedFiles, hasFiles ? { request } : undefined, NONE);
  const asked = files.kind === "ready" ? files.held.plain : undefined;
  const { overlap } = useAction();
  const [checking, setChecking] = useState(false);
  const [trouble, setTrouble] = useState<string>();
  const answers = questions.map((_, at) => draft?.answers[at] ?? NOTHING);
  const change = (at: number, to: OneAnswer) => {
    setTrouble(undefined);
    setDraft({ answers: answers.with(at, to) });
  };
  const open = canAnswer || refreshing;
  const busy = pending || checking;
  const send = async () => {
    if (!canAnswer || busy || !answers.some(isAnswered)) return;
    const reply = { answers: answers.map(({ picked, remark }) => ({ picked, ...(remark?.trim() ? { remark: remark.trim() } : {}) })) };
    if (pickedFiles(input, reply).length > 0) {
      // They may have changed since they were drawn: the server reads them once more.
      setChecking(true);
      const told = await overlap(async (ctx) => (asked ? await asked.trouble(reply, ctx) : t("askFailed")));
      setChecking(false);
      const problem = told.kind === "done" ? told.value : t("askFailed");
      setTrouble(problem ?? undefined);
      if (problem !== null) return;
    }
    await answer(reply);
  };
  const whole = !compact || isShort(input);
  const body = (
    <Form onFormSubmit={() => void send()}>
      <Stack align="stretch" gap={compact ? "medium" : "large"}>
        {(mine || whole ? questions : []).map((question, at) => (
          <section key={at} className={styles.part}>
            {/* Roam says the first above the form. */}
            {at > 0 && <Text className={styles.question}>{question.headline}</Text>}
            {question.context?.trim() && (!mine || !compact) && <Told text={question.context} />}
            {mine ? (
              <Given request={request} at={at} question={question} answer={mine.answers[at] ?? NOTHING} />
            ) : (
              open && <Question request={request} at={at} question={question} answer={answers[at]!} change={(to) => change(at, to)} disabled={busy} compact={compact} />
            )}
          </section>
        ))}
        {!whole && !mine && <div><Button hierarchy="secondary" type="button" onClick={openSheet}>{t(open ? "askOpen" : "askRead")}</Button></div>}
        {whole && open && !mine && questions.length > 1 && <Text className={styles.why}>{t("askSkip")}</Text>}
        {(trouble ?? (failed && canAnswer ? t("askFailed") : undefined)) && !mine && (
          <Notice.Root live={false} semantic="negative">
            <Notice.Icon />
            <Notice.Title role="alert">{trouble ?? t("askFailed")}</Notice.Title>
          </Notice.Root>
        )}
        {open && !mine && whole && (
          <Stack align="center" direction="row" gap="small" className={styles.actions}>
            {compact && <Button hierarchy="tertiary" type="button" onClick={openSheet}>{t("askOpen")}</Button>}
            <Button hierarchy="tertiary" type="button" disabled={!canAnswer || busy} onClick={() => void decline()}>{t("askDecline")}</Button>
            <Button type="submit" disabled={!canAnswer || !answers.some(isAnswered)} pending={busy}>{t("askSend")}</Button>
          </Stack>
        )}
      </Stack>
    </Form>
  );
  return session === undefined ? body : <FileLinks session={session as SessionId}>{body}</FileLinks>;
}
const NONE = [] as const;

const marked = new Marked(READING);
/** The agent's context, in a frame that says whose words these are. */
function Told({ text }: { readonly text: string }) {
  const { t } = useMessages(messages);
  const safe = useMemo(() => safeMarkdown(marked.lexer(text), { files: true }), [text]);
  return (
    <figure className={styles.told}>
      <figcaption>{t("askFrom")}</figcaption>
      <Markdown text={safe} components={COMPONENTS} />
    </figure>
  );
}
/** A link to a file of the session's opens in Roam's own viewer, where there is one beside the question. */
function ContextLink(props: MarkdownLinkProps) {
  const { target, children } = props;
  const path = target.kind === "web" ? "" : decodeURIComponent(target.raw);
  const openFile = useFileLink(path);
  if (target.kind === "web") return <markdownComponents.link {...props} />;
  return openFile ? <button type="button" className={styles.link} onClick={({ currentTarget }) => openFile(undefined, currentTarget)}>{children}</button> : <>{children}</>;
}
const COMPONENTS = { link: ContextLink };

type AtProps = { readonly request: RequestId; readonly at: number; readonly question: AskQuestion; readonly answer: OneAnswer };

/** What was answered: the picks with their pictures, then the person's words. */
function Given({ request, at, question: { options }, answer: { picked, remark } }: AtProps) {
  const { t } = useMessages(messages);
  const chosen = options.flatMap((option, index) => (picked.includes(option.label) ? [{ option, index }] : []));
  return (
    <Stack align="stretch" gap="small">
      {chosen.map(({ option, index }) => (
        <div key={option.label} className={styles.given}>
          {option.file && kindOf(option.file) === "Picture" && <div className={styles.small}><Picture request={request} at={at} index={index} option={option} file={option.file} /></div>}
          <div>
            <Text className={styles.pick}>{option.label}</Text>
            {option.file && kindOf(option.file) !== "Picture" && <FileRow request={request} at={at} index={index} file={option.file} />}
          </div>
        </div>
      ))}
      {remark && <Text className={styles.words}>{remark}</Text>}
      {chosen.length === 0 && !remark && <Text className={styles.why}>{t("askSkipped")}</Text>}
    </Stack>
  );
}

type QuestionProps = AtProps & { readonly change: (to: OneAnswer) => void; readonly disabled: boolean; readonly compact: boolean };

function Question({ request, at, question, answer, change, disabled, compact }: QuestionProps) {
  const { t } = useMessages(messages);
  const { headline, options, several } = question;
  const { picked, remark = "" } = answer;
  const set = (labels: readonly string[]) => change({ ...answer, picked: options.flatMap(({ label }) => (labels.includes(label) ? [label] : [])) });
  const toggle = (label: string, on: boolean) => set(on ? [...picked, label] : picked.filter((each) => each !== label));
  const choose = (label: string) => (several ? toggle(label, !picked.includes(label)) : set([label]));
  const control = ({ label }: AskOption) =>
    several ? (
      <Checkbox.Root checked={picked.includes(label)} onCheckedChange={(on: boolean) => toggle(label, on)}><Checkbox.Indicator /></Checkbox.Root>
    ) : (
      <Radio.Root value={label}><Radio.Indicator /></Radio.Root>
    );
  const tiles = options.length > 0 && options.every(({ file }) => file && kindOf(file) === "Picture");
  const field = options.length === 0 ? t("askYourAnswer") : picked.length ? t("askRemark", listed(picked, t("askAnd"))) : t("askOwnWords");
  return (
    <Stack align="stretch" gap="medium">
      {options.length > 0 && (
        <Fieldset.Root
          aria-label={several ? headline : undefined}
          disabled={disabled}
          render={several ? undefined : <Radio.Group aria-label={headline} value={picked[0] ?? ""} onValueChange={(label) => set([String(label)])} />}
        >
          <Options request={request} at={at} options={options} picked={picked} choose={choose} control={control} tiles={tiles} />
        </Fieldset.Root>
      )}
      {/* A radio can't be unmarked by itself. */}
      {!several && picked.length > 0 && (
        <div><Button hierarchy="tertiary" density="compact" type="button" disabled={disabled} onClick={() => set([])}>{t("askClear")}</Button></div>
      )}
      {!compact && (
        <Field.Root>
          <TextArea aria-label={field} placeholder={field} disabled={disabled} rows={options.length === 0 ? 4 : 2} value={remark} onValueChange={(text) => change({ picked, ...(text === "" ? {} : { remark: String(text) }) })} />
        </Field.Root>
      )}
    </Stack>
  );
}
const listed = (names: readonly string[], and: string) => (names.length < 2 ? names.join() : `${names.slice(0, -1).join(", ")}${and}${names.at(-1)}`);

/** An option's words beside its control. A tile is too narrow for the mark there: it stands below. */
function Choice({ option: { label, why, recommended: mark }, control, tile }: { readonly option: AskOption; readonly control: ReactNode; readonly tile: boolean }) {
  const { t } = useMessages(messages);
  const recommended = mark && !tile;
  return (
    <SelectionControlAndLabel className={styles.choice} control={control}>
      <span className={styles.label}>{label}</span>
      {(recommended || why) && (
        <span className={styles.why}>
          {recommended && <span className={styles.mark}>{t("askRecommended")}</span>}
          {recommended && why && " · "}
          {why}
        </span>
      )}
    </SelectionControlAndLabel>
  );
}

/** A picture that has loaded, and the option it is of. */
type Shown = ImageViewerItem & { readonly option: string };

/** The options in rows; as tiles side by side when each is a picture. A press on a picture shows it large. */
function Options({ request, at, options, picked, choose, control, tiles }: {
  readonly request: RequestId;
  readonly at: number;
  readonly options: readonly AskOption[];
  readonly picked: readonly string[];
  readonly choose: (label: string) => void;
  readonly control: (option: AskOption) => ReactNode;
  readonly tiles: boolean;
}) {
  const { t } = useMessages(messages);
  const [viewer] = useState(() => ImageViewer.createHandle<Shown>());
  const [loaded, setLoaded] = useState<Readonly<Record<string, Shown>>>({});
  const pictures = useMemo(() => options.flatMap(({ label }) => loaded[label] ?? []), [options, loaded]);
  return (
    <>
      <div className={tiles ? styles.tiles : styles.options}>
        {options.map((option, index) => {
          const { label, file } = option;
          const picture = file && kindOf(file) === "Picture" && (
            <Picture request={request} at={at} index={index} option={option} file={file} viewer={viewer} pictures={pictures} onLoad={(shown) => setLoaded((now) => ({ ...now, [label]: shown }))} />
          );
          return (
            <div key={label} className={tiles ? styles.tile : styles.option} data-picked={picked.includes(label) || undefined}>
              {tiles ? picture : null}
              <Choice option={option} control={control(option)} tile={tiles} />
              {tiles && option.recommended && <Text className={styles.below}>{t("askRecommended")}</Text>}
              {!tiles && picture && <div className={styles.small}>{picture}</div>}
              {file && kindOf(file) !== "Picture" && <FileRow request={request} at={at} index={index} file={file} />}
            </div>
          );
        })}
      </div>
      <ImageViewer.Root handle={viewer}>
        <ImageViewer.Popup>
          <ImageViewer.Picture />
          <ImageViewer.Actions>
            <ChooseThis choose={(label) => { if (!picked.includes(label)) choose(label); viewer.close(); }} />
          </ImageViewer.Actions>
          <ImageViewer.Previous />
          <ImageViewer.Next />
          <ImageViewer.Close />
        </ImageViewer.Popup>
      </ImageViewer.Root>
    </>
  );
}

function ChooseThis({ choose }: { readonly choose: (label: string) => void }) {
  const { t } = useMessages(messages);
  const { picture, index, count } = ImageViewer.usePicture<Shown>();
  return (
    <>
      <span className={styles.caption}>{t("askPicture", picture.option, index + 1, count)}</span>
      <Button type="button" onClick={() => choose(picture.option)}>{t("askChoose")}</Button>
    </>
  );
}

type FileProps = { readonly request: RequestId; readonly at: number; readonly index: number; readonly file: AskFile };

/** Reads an option's file: its bytes when they are the ones asked about, else why not, in words. Undefined until it can. */
function useFile({ request, at, index, file }: FileProps): ((ctx: Context) => Promise<Blob | string>) | undefined {
  const { t } = useMessages(messages);
  const hold = useHeld(AskedFiles, { request }, NONE);
  const asked = hold.kind === "ready" ? hold.held.plain : undefined;
  return useMemo(() => {
    if (asked === undefined) return undefined;
    return async (ctx) => {
      // Without a way to see that these are the bytes asked about, none are shown.
      if (globalThis.crypto?.subtle === undefined) return t("askNoCheck");
      const name = nameOf(file);
      const found = await asked.address({ question: at, option: index }, ctx);
      if ("trouble" in found) return found.trouble;
      const answer = await fetch(found.url, { signal: ctx.abortSignal ?? null });
      if (!answer.ok) return t("askNoFile", name);
      const bytes = await answer.arrayBuffer();
      const hash = [...new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))].map((byte) => byte.toString(16).padStart(2, "0")).join("");
      return hash === file.sha256 ? new Blob([bytes], { type: PICTURES[name.slice(name.lastIndexOf(".") + 1).toLowerCase()] ?? "application/octet-stream" }) : t("askChanged", name);
    };
  }, [asked, at, index, file, t]);
}
const PICTURES: Readonly<Record<string, string>> = { png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg", gif: "image/gif", webp: "image/webp", avif: "image/avif" };

function Picture({ option: { label }, viewer, pictures = [], onLoad, ...props }: FileProps & {
  readonly option: AskOption;
  readonly viewer?: ImageViewerHandle<Shown>;
  readonly pictures?: readonly Shown[];
  readonly onLoad?: (shown: Shown) => void;
}) {
  const { t } = useMessages(messages);
  const read = useFile(props);
  const { overlap } = useAction();
  const [src, setSrc] = useState<string>();
  const [trouble, setTrouble] = useState<string>();
  const cannot = t("askNoFile", nameOf(props.file));
  useEffect(() => {
    if (read === undefined) return;
    const left = new AbortController();
    let url: string | undefined;
    void overlap((ctx) => read(withAbortSignal(left.signal, ctx))).then((answer) => {
      if (left.signal.aborted) return;
      const told = answer.kind === "done" ? answer.value : cannot;
      if (typeof told === "string") return setTrouble(told);
      url = URL.createObjectURL(told);
      setSrc(url);
      setTrouble(undefined);
    });
    return () => {
      left.abort();
      if (url) URL.revokeObjectURL(url);
    };
  }, [read, overlap, cannot]);
  if (trouble !== undefined) return <div className={styles.picture}><Text className={styles.why}>{trouble}</Text></div>;
  const image = src && <img src={src} alt={viewer ? "" : label} onError={() => setTrouble(cannot)} onLoad={({ currentTarget: { naturalWidth: width, naturalHeight: height } }) => onLoad?.({ option: label, src, alt: label, width, height })} />;
  if (viewer === undefined) return <div className={styles.picture}>{image}</div>;
  const index = pictures.findIndex(({ option }) => option === label);
  return (
    <ImageViewer.Trigger className={styles.picture} aria-label={t("askLarge", label)} handle={viewer} pictures={pictures} index={Math.max(0, index)} disabled={index < 0}>
      {image}
    </ImageViewer.Trigger>
  );
}

/** A file that isn't drawn here: its name, what it is, and a button that opens it in Roam's viewer, or saves it where the page has none. */
function FileRow(props: FileProps) {
  const { t } = useMessages(messages);
  const { file } = props;
  const read = useFile(props);
  const openFile = useFileLink(file.path);
  const action = useAction();
  const [trouble, setTrouble] = useState<string>();
  const name = nameOf(file);
  const open = (origin: Element) =>
    void action.run(async (ctx) => (read ? await read(ctx) : t("askNoFile", name))).then((answer) => {
      const told = answer.kind === "done" ? answer.value : t("askNoFile", name);
      setTrouble(typeof told === "string" ? told : undefined);
      if (typeof told === "string") return;
      if (openFile) return openFile(undefined, origin);
      const url = URL.createObjectURL(told);
      Object.assign(document.createElement("a"), { href: url, download: name }).click();
      setTimeout(() => URL.revokeObjectURL(url), 60_000);
    });
  return (
    <div className={styles.file}>
      <button type="button" className={styles.link} aria-label={t("askOpenFile", name)} disabled={action.pending} onClick={({ currentTarget }) => open(currentTarget)}>{name}</button>
      <span className={styles.why}>{trouble ?? aboutFile(file)}</span>
    </div>
  );
}
