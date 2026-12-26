// Makes an agent, or changes one: a draft until Save. A name, instructions and a model are enough; the rest is as a plain
// chat has it. What few need stands under More.

import { Button, TextArea } from "@earendil-works/elanor-react";
import type { Context, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { CheckRow, CloseSmallIcon, ErrorLine, InputRow, PickRow, RowHeading, RowList, SheetFrame, SwitchRow, useAction, useMessages, ValueRow } from "@earendil-works/pi-roam/v1/web";
import { firstOffered, ModelPicker, useSessionModels } from "@earendil-works/pi-roam/v1/web/providers";
import { useEffect, useId, useMemo, useRef, useState } from "react";
import styles from "./agents.module.css";
import type { AgentsProps } from "./agents-view.tsx";
import type { Agent, Change, Fields, Options } from "./contract.ts";
import { messages } from "./messages.ts";
import { Picture } from "./picture.tsx";

/** `agent` null: a new one, with what `like` has. */
export type Editing = { readonly agent: string | null; readonly like: string | null };
type FormProps = {
  /** Global, by its id. */
  readonly workspace: WorkspaceId;
  readonly editing: Editing;
  readonly can: NonNullable<AgentsProps["held"]["can"]["edit"]>;
  readonly agents: readonly Agent[];
  readonly picture: Blob | null | undefined;
  /** Also when nothing was saved; `agent`: the one that was. */
  readonly onClose: (agent?: string) => void;
};
type Loaded = { readonly options: Options; readonly fields: Fields; readonly version: number };

const PLAIN: Fields = { name: "", purpose: "", role: "", model: "", thinking: "medium", tools: null, projects: null, mayStart: [], otherModels: [], whenAgentStarts: "session", lasting: false, chatStyle: null };
/** What a list of tools begins with: Pi Roam's own four. */
const FIRST_TOOLS = ["read", "write", "edit", "bash"];

export function AgentForm(props: FormProps) {
  const { t } = useMessages(messages);
  const { editing: { agent, like }, can, onClose } = props;
  const loading = useAction();
  const [loaded, setLoaded] = useState<Loaded>();
  // biome-ignore lint/correctness/useExhaustiveDependencies: as it was when it was opened: a change since must not pass for one its person has seen
  useEffect(() => {
    void loading.overlap(async (ctx) => {
      const from = agent ?? like;
      const [options, now] = await Promise.all([can.options({}, ctx), from === null ? undefined : can.fields({ agent: from }, ctx)]);
      const fields = now?.fields ?? PLAIN;
      return { options, version: now?.version ?? 0, fields: agent === null && like !== null ? { ...fields, name: t("copyOf", fields.name) } : fields };
    }).then((result) => result.kind === "done" && setLoaded(result.value));
  }, []);
  return (
    <SheetFrame title={agent === null ? t("newAgent") : t("editAgent")} onClose={() => onClose()}>
      {loaded === undefined ? loading.error === undefined ? <p role="status">{t("loading")}</p> : <ErrorLine text={loading.error} /> : <Form {...props} {...loaded} />}
    </SheetFrame>
  );
}

function Form({ workspace, editing: { agent }, can, agents, picture, onClose, options, fields, version }: FormProps & Loaded) {
  const { t, locale } = useMessages(messages);
  /** What is saved, as far as this form knows. */
  const [base, setBase] = useState({ was: fields, version });
  const { was } = base;
  const [draft, setDraft] = useState(fields);
  const set = (change: Change) => setDraft((now) => ({ ...now, ...change }));
  const [more, setMore] = useState(false);
  /** Null: taken away. */
  const [chosen, setChosen] = useState<File | null>();
  const [newer, setNewer] = useState<{ readonly by: string; readonly at: number }>();
  const [request] = useState(() => crypto.randomUUID());
  /** A new one, once it is made: what is saved after that changes it. */
  const [made, setMade] = useState<string | null>(agent);
  const file = useRef<HTMLInputElement>(null);
  const end = useRef<HTMLDivElement>(null);
  useEffect(() => void (newer && end.current?.scrollIntoView({ block: "end" })), [newer]);
  const role = useId();
  const action = useAction();
  const models = useSessionModels(workspace, "new");
  const rows = models.kind === "ready" ? models.rows : undefined;
  const { tools, projects, mayStart, otherModels } = draft;
  const choice = (id: string) => options.models.find((each) => each.id === id);
  const idOf = (model: { readonly provider: string; readonly model: string }) => options.models.find((each) => each.provider === model.provider && each.model === model.model)?.id;
  // A new one begins with the model a new chat would have.
  const first = firstOffered(rows);
  useEffect(() => {
    if (agent === null && first !== null) setDraft((now) => (now.model === "" ? { ...now, model: idOf(first) ?? "" } : now));
  }, [first?.model]);
  const others = agents.filter(({ id, mayEdit }) => mayEdit && id !== agent);
  const toolRows = [...options.tools, ...(tools ?? []).filter((id) => !options.tools.some((each) => each.id === id)).map((id) => ({ id, name: t("notHere", id) }))];
  const changed: Change = Object.fromEntries(Object.entries(draft).filter(([name, value]) => JSON.stringify(value) !== JSON.stringify(was[name as keyof Fields])));
  const missing = draft.name.trim() === "" ? t("needName") : draft.role.trim() === "" ? t("needRole") : draft.model === "" ? t("needModel") : undefined;
  const save = (anyway: boolean) =>
    action.run(async (ctx: Context) => {
      const saving = made === null ? await can.make({ request, fields: draft, ...(anyway ? { anyway } : {}) }, ctx)
        : Object.keys(changed).length === 0 ? undefined : await can.change({ agent: made, fields: changed, ...(anyway ? {} : { version: base.version }) }, ctx);
      if (saving?.newer) return void setNewer(saving.newer);
      // Its picture goes on its own: refused, the rest is saved.
      if (saving !== undefined) setBase({ was: draft, version: saving.version });
      const id = saving?.agent ?? made!;
      setMade(id);
      if (chosen !== undefined) await can.setPicture({ agent: id, picture: chosen === null ? null : new Uint8Array(await chosen.arrayBuffer()) }, ctx);
      onClose(id);
    });
  const toggled = <T extends string>(all: readonly T[], one: T, on: boolean) => (on ? [...all, one] : all.filter((each) => each !== one));
  const model = choice(draft.model);
  const shown = useMemo(() => (chosen === undefined ? picture : chosen), [chosen, picture]);
  return (
    <>
      <RowList data={{ "data-agent-form": agent ?? "" }}>
        <InputRow label={t("name")} value={draft.name} onChange={(name) => set({ name })} autoFocus={agent === null} data={{ "data-agent-name": "" }} />
        <div className={styles.field}>
          <label htmlFor={`${role}-purpose`}>{t("purpose")}</label>
          <TextArea id={`${role}-purpose`} rows={2} value={draft.purpose} placeholder={t("purposeHint")} onValueChange={(value) => set({ purpose: String(value) })} data-agent-purpose="" />
        </div>
        <div className={styles.field}>
          <label htmlFor={role}>{t("instructions")}</label>
          <TextArea id={role} rows={8} value={draft.role} placeholder={t("roleHint")} onValueChange={(value) => set({ role: String(value) })} data-agent-role="" />
        </div>
        <ModelPicker models={rows} value={model === undefined ? null : { provider: model.provider, model: model.model, thinking: draft.thinking }} onChange={(value) => set({ model: idOf(value) ?? draft.model, thinking: value.thinking })} variant="rows" />
        {draft.model !== "" && model === undefined && <div className={styles.field}><span className={styles.muted}>{t("modelNotHere", draft.model)}</span></div>}
        <PickRow
          label={t("tools")} value={tools === null ? "every" : "some"} options={[{ value: "every", label: t("everyTool") }, { value: "some", label: t("someTools") }]} data={{ "data-agent-tools": "" }}
          onPick={(value) => set(value === "every" ? { tools: null, whenAgentStarts: "session" } : { tools: tools ?? was.tools ?? FIRST_TOOLS, mayStart: [] })}
        />
        {tools !== null && <div className={styles.within}>{toolRows.map(({ id, name }) => <CheckRow key={id} label={name} checked={tools.includes(id)} onChange={(on) => set({ tools: toggled(tools, id, on) })} data={{ "data-agent-tool": id }} />)}</div>}
        <PickRow
          label={t("worksIn")} value={projects === null ? "every" : "some"} options={[{ value: "every", label: t("everywhere") }, { value: "some", label: t("someProjects") }]} data={{ "data-agent-where": "" }}
          onPick={(value) => set({ projects: value === "every" ? null : (projects ?? was.projects ?? []) })}
        />
        {projects !== null && <div className={styles.within}>{options.projects.map(({ workspace, name }) => <CheckRow key={workspace} label={name} checked={projects.includes(workspace)} onChange={(on) => set({ projects: toggled(projects, workspace, on) })} data={{ "data-agent-works": name }} />)}</div>}
        <ValueRow label={t("picture")} control={
          <span className={styles.choose}>
            <Picture picture={shown} size="small" />
            <Button density="compact" hierarchy="secondary" onClick={() => file.current?.click()}>{t("choose")}</Button>
            {shown !== null && <Button density="compact" hierarchy="tertiary" aria-label={t("noPicture")} onClick={() => setChosen(null)}><CloseSmallIcon /></Button>}
            <input ref={file} className={styles.unseen} type="file" accept="image/png,image/webp" aria-label={t("picture")} tabIndex={-1} data-agent-picture-file="" onChange={(event) => { const [picked] = event.currentTarget.files ?? []; if (picked) setChosen(picked); event.currentTarget.value = ""; }} />
          </span>
        } />
        <PickRow label={t("chatStyle")} description={t("chatStyleHint")} value={draft.chatStyle ?? ""} options={[{ value: "", label: t("asSettings") }, { value: "full", label: t("full") }, { value: "chat", label: t("chat") }]} onPick={(value) => set({ chatStyle: value === "" ? null : (value as "full" | "chat") })} data={{ "data-agent-style": "" }} />
      </RowList>
      {!more ? <div><Button hierarchy="tertiary" density="compact" onClick={() => setMore(true)} data-agent-more="">{t("more")}</Button></div> : (
        <>
          <RowHeading>{t("mayStart")}</RowHeading>
          <RowList>
            {tools !== null || others.length === 0 ? <ValueRow label={t(others.length === 0 ? "nobodyElse" : "startsNeedAll")} />
              : others.map(({ id, name, purpose }) => <CheckRow key={id} label={name} description={purpose} checked={mayStart.includes(id)} onChange={(on) => set({ mayStart: toggled(mayStart, id, on) })} data={{ "data-agent-may-start": id }} />)}
          </RowList>
          <RowHeading>{t("asOther")}</RowHeading>
          <RowList>
            <PickRow label={t("startedAs")} description={tools === null ? t("subagentNeeds") : undefined} value={draft.whenAgentStarts} options={[{ value: "session", label: t("aSession") }, ...(tools === null ? [] : [{ value: "subagent" as const, label: t("aSubagent") }])]} onPick={(whenAgentStarts) => set({ whenAgentStarts })} data={{ "data-agent-started-as": "" }} />
            {otherModels.map((id) => <ValueRow key={id} label={t("mayRunOn")} value={id} more={{ label: t("remove", id), onChoose: () => set({ otherModels: otherModels.filter((each) => each !== id) }) }} />)}
            <div className={styles.field}>
              <span>{t("otherModels")}</span>
              <span className={styles.muted}>{t("otherModelsHint")}</span>
              <ModelPicker models={rows} value={null} onChange={(value) => { const id = idOf(value); if (id !== undefined && id !== draft.model && !otherModels.includes(id)) set({ otherModels: [...otherModels, id] }); }} variant="field" />
            </div>
            <SwitchRow label={t("lasting")} description={t("lastingHint")} checked={draft.lasting} onChange={(lasting) => set({ lasting })} />
          </RowList>
        </>
      )}
      <ErrorLine text={action.error} />
      {newer && <p className={styles.muted} role="status" data-agent-newer="">{t("newer", newer.by, timeOf(newer.at, locale))}</p>}
      <div ref={end} className={styles.footer}>
        {missing !== undefined && <span className={styles.muted}>{missing}</span>}
        <Button hierarchy="secondary" onClick={() => onClose()}>{t("cancel")}</Button>
        <Button hierarchy="primary" disabled={missing !== undefined} pending={action.pending} onClick={() => void save(newer !== undefined)} data-agent-save="">{t(newer ? "saveAnyway" : agent === null ? "create" : "save")}</Button>
      </div>
    </>
  );
}

/** Today by its time alone. */
export function timeOf(at: number, locale: string | undefined): string {
  const day = (ms: number) => new Date(ms).toDateString();
  return new Intl.DateTimeFormat(locale, { ...(day(at) === day(Date.now()) ? {} : { dateStyle: "medium" as const }), timeStyle: "short" }).format(at);
}
