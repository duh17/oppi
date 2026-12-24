// Cron expressions: five numeric fields, or six with seconds first (which must be 0, as runs start on the minute). Several
// expressions joined by ";" are due when any is, for times of day that share no minute ("45 9 * * *; 30 17 * * *").
// Read by the server, which finds the times, and by the page, which says them in words.

export type CronSpec = {
  readonly minutes: ReadonlySet<number>;
  readonly hours: ReadonlySet<number>;
  readonly days: ReadonlySet<number>;
  readonly months: ReadonlySet<number>;
  /** 0 is Sunday. */
  readonly weekdays: ReadonlySet<number>;
  /** Both day fields name days: then either may match, as in every cron. */
  readonly eitherDay: boolean;
};

function field(text: string, min: number, max: number): ReadonlySet<number> {
  const values = new Set<number>();
  for (const part of text.split(",")) {
    const found = /^(?:\*|(\d+)(?:-(\d+))?)(?:\/(\d+))?$/.exec(part);
    if (found === null) throw new Error(`"${part}" is not a number, a range, * or a step.`);
    const low = found[1] === undefined ? min : Number(found[1]);
    const high = found[1] === undefined ? max : Number(found[2] ?? found[1]);
    const step = Number(found[3] ?? 1);
    if (low < min || high > max || low > high || step < 1) throw new Error(`"${part}" is outside ${min} to ${max}.`);
    for (let value = low; value <= high; value += step) values.add(value);
  }
  return values;
}

/** `expression` with one space wherever it has white space. */
export const tidied = (expression: string) => expression.trim().replace(/\s+/g, " ");

/** Reads `expression`; throws what is wrong with it, in words. */
export function cronSpecs(expression: string): readonly CronSpec[] {
  return expression.split(";").map((each) => {
    const fields = each.trim().split(/\s+/);
    if (fields.length === 6 && fields.shift() !== "0") throw new Error("The seconds must be 0: runs start on the minute.");
    if (fields.length !== 5) throw new Error("A cron expression has five fields: minute, hour, day, month, weekday.");
    const [minute, hour, day, month, weekday] = fields as [string, string, string, string, string];
    return {
      minutes: field(minute, 0, 59),
      hours: field(hour, 0, 23),
      days: field(day, 1, 31),
      months: field(month, 1, 12),
      weekdays: new Set([...field(weekday, 0, 7)].map((value) => value % 7)),
      eitherDay: !day.startsWith("*") && !weekday.startsWith("*"),
    };
  });
}

/** What the page's simple form edits: times of day ("09:45") on weekdays (0 is Sunday). */
export type DaysAndTimes = { readonly times: readonly string[]; readonly weekdays: readonly number[] };

const ALL_DAYS = [0, 1, 2, 3, 4, 5, 6];
const pad = (value: number) => String(value).padStart(2, "0");

/** `expression` as days and times; undefined when it says more than that. */
export function daysAndTimes(expression: string): DaysAndTimes | undefined {
  let specs: readonly CronSpec[];
  try {
    specs = cronSpecs(expression);
  } catch {
    return undefined;
  }
  const weekdays = [...specs[0]!.weekdays].sort((a, b) => a - b);
  const times = new Set<string>();
  for (const spec of specs) {
    // Then it runs on more days than its weekdays.
    if (spec.eitherDay) return undefined;
    if (spec.days.size !== 31 || spec.months.size !== 12) return undefined;
    if ([...spec.weekdays].sort((a, b) => a - b).join() !== weekdays.join()) return undefined;
    if (spec.hours.size * spec.minutes.size > 12) return undefined;
    for (const hour of spec.hours) for (const minute of spec.minutes) times.add(`${pad(hour)}:${pad(minute)}`);
  }
  return { times: [...times].sort(), weekdays };
}

/** The shortest expression for `times` on `weekdays`. */
export function cronOf({ times, weekdays }: DaysAndTimes): string {
  const byMinute = new Map<number, number[]>();
  for (const time of [...new Set(times)].sort()) {
    const [hour, minute] = time.split(":").map(Number) as [number, number];
    byMinute.set(minute, [...(byMinute.get(minute) ?? []), hour]);
  }
  const days = [...new Set(weekdays)].sort((a, b) => a - b);
  const on = days.length === ALL_DAYS.length ? "*" : days.join() === "1,2,3,4,5" ? "1-5" : days.join(",");
  return [...byMinute].map(([minute, hours]) => `${minute} ${hours.join(",")} * * ${on}`).join("; ");
}
