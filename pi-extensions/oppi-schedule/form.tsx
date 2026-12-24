// Makes a schedule or edits one: a draft until Save, so nothing half changed ever runs.

import { Button, TextArea } from "@earendil-works/elanor-react";
import { type Context, type EpochMs, PI_WORKSPACE, type ThingId, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { AddIcon, CloseSmallIcon, ErrorLine, InputRow, PickRow, RowList, SheetFrame, useAction, useLinks, useMakeIn, useMessages, useRolePlaces, useWorkspace } from "@earendil-works/pi-roam/v1/web";
import { ModelPicker, useSessionModels } from "@earendil-works/pi-roam/v1/web/providers";
import { useMemo, useState } from "react";
import { type Definition, type Draft, LATE_MS, LIMIT_MS, ScheduleKind, type Trigger } from "./contract.ts";
import { cronOf, daysAndTimes } from "./cron.ts";
import { messages } from "./messages.ts";
import styles from "./schedule.module.css";
import { ownZone, span, weekday } from "./words.ts";

type Editing = {
  readonly workspace: WorkspaceId;
  readonly thing: ThingId;
  readonly name: string;
  readonly definition: Definition;
  readonly change: (args: { version: number; draft: Draft }, ctx: Context) => Promise<null>;
};
type Repeats = "days" | "every" | "once" | "cron";
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
/** What is missing when no time comes of it; an interval is never missing. */
const NEEDS = { days: "needDays", every: "needDays", once: "needDate", cron: "needCron" } as const;
/** Monday first, as most of the world has it. */
const WEEK = [1, 2, 3, 4, 5, 6, 0];
const LATE = [0, 1, 6, 12, 24, 72, 168].map((hours) => hours * HOUR);
const LIMIT = [30 * MINUTE, HOUR, 2 * HOUR, 4 * HOUR, 8 * HOUR, DAY];

const pad = (value: number) => String(value).padStart(2, "0");
/** A time as a date field takes it, in this browser's zone. */
const local = (ms: number) => {
  const at = new Date(ms);
  return `${at.getFullYear()}-${pad(at.getMonth() + 1)}-${pad(at.getDate())}T${pad(at.getHours())}:${pad(at.getMinutes())}`;
};

function useWhen(trigger: Trigger | undefined) {
  const simple = trigger?.type === "cron" ? daysAndTimes(trigger.expression) : undefined;
  const [repeats, setRepeats] = useState<Repeats>(trigger === undefined || simple ? "days" : trigger.type === "at" ? "once" : trigger.type === "every" ? "every" : "cron");
  const [days, setDays] = useState<readonly number[]>(simple?.weekdays ?? [1, 2, 3, 4, 5]);
  const [times, setTimes] = useState<readonly string[]>(simple?.times ?? ["09:00"]);
  const [every, setEvery] = useState(trigger?.type === "every" ? trigger.intervalMs : HOUR);
  const [once, setOnce] = useState(() => local(trigger?.type === "at" ? trigger.at : Math.ceil(Date.now() / HOUR) * HOUR));
  const [cron, setCron] = useState(trigger?.type === "cron" ? trigger.expression : "0 9 * * 1-5");
  const [timeZone, setTimeZone] = useState(trigger?.timeZone ?? ownZone());
  const value: Trigger | undefined =
    repeats === "days"
      ? days.length > 0 && times.length > 0 && times.every(Boolean) ? { type: "cron", expression: cronOf({ times, weekdays: days }), timeZone } : undefined
      : repeats === "every" ? { type: "every", intervalMs: every, timeZone }
      : repeats === "once" ? (once === "" ? undefined : { type: "at", at: new Date(once).getTime() as EpochMs, timeZone })
      : cron.trim() === "" ? undefined : { type: "cron", expression: cron.trim(), timeZone };
  return { repeats, setRepeats, days, setDays, times, setTimes, every, setEvery, once, setOnce, cron, setCron, timeZone, setTimeZone, value };
}

/** `at`: a new one is offered for once, then. */
export function ScheduleForm({ editing: now, at, onClose }: { readonly editing?: Editing; readonly at?: number | undefined; readonly onClose: () => void }) {
  // As it was when it was opened: somebody else's change meanwhile must not pass for one its person has seen.
  const [editing] = useState(now);
  const { t, locale } = useMessages(messages);
  const [workspace, setWorkspace] = useState<WorkspaceId | undefined>(editing?.workspace);
  const [name, setName] = useState(editing?.name ?? "");
  const [prompt, setPrompt] = useState(editing?.definition.prompt ?? "");
  const [model, setModel] = useState<ModelChoice | null>(editing?.definition.model ?? null);
  const [lateMs, setLateMs] = useState(editing?.definition.lateMs ?? LATE_MS);
  const [limitMs, setLimitMs] = useState(editing?.definition.limitMs ?? LIMIT_MS);
  const [more, setMore] = useState(false);
  const when = useWhen(editing?.definition.trigger ?? (at === undefined ? undefined : { type: "at", at: at as EpochMs, timeZone: ownZone() }));
  const places = useRolePlaces(PI_WORKSPACE, MAKES);
  const projects = useMemo(
    () => (places.kind === "ready" ? places.rows.map(({ workspace, name, path }) => ({ value: workspace as string, label: [...path.slice(1, -1).map((step) => step.name), path.length > 1 ? name : "Global"].join(" › ") })).sort((a, b) => a.label.localeCompare(b.label)) : []),
    [places],
  );
  const models = useSessionModels(workspace, "new");
  const place = useWorkspace(editing?.workspace ?? PI_WORKSPACE, NOTHING);
  const makeIn = useMakeIn();
  const links = useLinks();
  const action = useAction();
  const missing = workspace === undefined ? t("needProject") : name.trim() === "" ? t("needName") : prompt.trim() === "" ? t("needPrompt") : when.value === undefined ? t(NEEDS[when.repeats]) : undefined;
  const save = async () => {
    if (missing !== undefined || workspace === undefined || when.value === undefined) return;
    const draft: Draft = { trigger: when.value, prompt, model, lateMs, limitMs };
    const done = await action.run(async (ctx) => {
      if (editing === undefined) return (await makeIn(workspace, ScheduleKind, { name: name.trim(), input: draft }, ctx)).thing as ThingId;
      await now!.change({ version: editing.definition.version, draft }, ctx);
      if (name.trim() !== editing.name && place.kind === "ready") await place.held.can.rename?.renameThing({ thing: editing.thing, name: name.trim() }, ctx);
      return undefined;
    });
    if (done.kind !== "done") return;
    onClose();
    if (done.value !== undefined) links.open({ kind: "thing", workspace, thing: done.value });
  };
  const withCurrent = (values: readonly number[], current: number) => [...new Set([...values, current])].sort((a, b) => a - b);
  return (
    <SheetFrame title={t(editing ? "editTitle" : "new")} onClose={onClose}>
      <RowList data={{ "data-schedule-form": "" }}>
        <InputRow label={t("name")} value={name} onChange={setName} autoFocus={editing === undefined} />
        {editing === undefined && <PickRow label={t("project")} options={projects} value={workspace ?? ""} placeholder="…" onPick={(value) => setWorkspace(value as WorkspaceId)} />}
        <div className={styles.field}>
          <label htmlFor="schedule-prompt">{t("prompt")}</label>
          <TextArea id="schedule-prompt" rows={6} value={prompt} placeholder={t("promptHint")} onValueChange={(value) => setPrompt(String(value))} />
        </div>
        <PickRow<Repeats>
          label={t("repeats")}
          value={when.repeats}
          options={[{ value: "days", label: t("onDays") }, { value: "every", label: t("every") }, { value: "once", label: t("once") }, { value: "cron", label: t("cron") }]}
          onPick={when.setRepeats}
        />
        {when.repeats === "days" && (
          <>
            <div className={styles.field}>
              <span>{t("days")}</span>
              <div className={styles.chips}>
                {WEEK.map((day) => {
                  const on = when.days.includes(day);
                  return (
                    <Button key={day} density="compact" hierarchy={on ? "primary" : "secondary"} aria-pressed={on} aria-label={weekday(day, locale)} onClick={() => when.setDays(on ? when.days.filter((each) => each !== day) : [...when.days, day])}>
                      {weekday(day, locale, "short")}
                    </Button>
                  );
                })}
              </div>
            </div>
            <div className={styles.field}>
              <span>{t("times")}</span>
              <div className={styles.chips}>
                {when.times.map((time, index) => (
                  // biome-ignore lint/suspicious/noArrayIndexKey: a time is known by its place while it is typed
                  <span className={styles.time} key={index}>
                    <input className={styles.picker} type="time" aria-label={t("times")} value={time} onChange={(event) => when.setTimes(when.times.with(index, event.currentTarget.value))} />
                    {when.times.length > 1 && <Button density="compact" hierarchy="tertiary" aria-label={t("removeTime", time)} onClick={() => when.setTimes(when.times.toSpliced(index, 1))}><CloseSmallIcon /></Button>}
                  </span>
                ))}
                <Button density="compact" hierarchy="tertiary" iconStart={<AddIcon />} onClick={() => when.setTimes([...when.times, "17:00"])}>{t("addTime")}</Button>
              </div>
            </div>
          </>
        )}
        {when.repeats === "every" && <PickRow label={t("every")} value={String(when.every)} options={withCurrent([15 * MINUTE, 30 * MINUTE, HOUR, 2 * HOUR, 6 * HOUR, 12 * HOUR, DAY, 7 * DAY], when.every).map((ms) => ({ value: String(ms), label: span(ms, locale) }))} onPick={(value) => when.setEvery(Number(value))} />}
        {when.repeats === "once" && <div className={styles.field}><label htmlFor="schedule-once">{t("date")}</label><input className={styles.picker} id="schedule-once" type="datetime-local" value={when.once} onChange={(event) => when.setOnce(event.currentTarget.value)} /></div>}
        {when.repeats === "cron" && <InputRow label={t("cron")} value={when.cron} onChange={when.setCron} />}
        {!more ? (
          <div className={styles.field}><div><Button hierarchy="tertiary" density="compact" onClick={() => setMore(true)}>{t("more")}</Button></div></div>
        ) : (
          <>
            {/* A date is in the time zone of this browser, and an interval is in none. */}
            {(when.repeats === "days" || when.repeats === "cron") && <InputRow label={t("timeZone")} value={when.timeZone} onChange={when.setTimeZone} />}
            <ModelPicker models={models.kind === "ready" ? models.rows : undefined} value={model} onChange={setModel} onNone={() => setModel(null)} variant="rows" />
            {/* The picker's own words for none are "Choose a model". */}
            {model === null && <div className={styles.field}><span className={styles.muted}>{t("modelOfPlace")}</span></div>}
            <PickRow label={t("late")} description={t("lateHint")} value={String(lateMs)} options={withCurrent(LATE, lateMs).map((ms) => ({ value: String(ms), label: ms === 0 ? t("notAtAll") : span(ms, locale) }))} onPick={(value) => setLateMs(Number(value))} />
            <PickRow label={t("limit")} value={String(limitMs)} options={withCurrent(LIMIT, limitMs).map((ms) => ({ value: String(ms), label: span(ms, locale) }))} onPick={(value) => setLimitMs(Number(value))} />
          </>
        )}
      </RowList>
      <ErrorLine text={action.error} />
      <div className={styles.footer}>
        {missing !== undefined && <span className={styles.muted}>{missing}</span>}
        <Button hierarchy="secondary" onClick={onClose}>{t("cancel")}</Button>
        <Button hierarchy="primary" disabled={missing !== undefined} pending={action.pending} onClick={() => void save()}>{t(editing ? "save" : "create")}</Button>
      </div>
    </SheetFrame>
  );
}

const NOTHING = [] as const;
const MAKES = { containers: true, makes: ScheduleKind } as const;
