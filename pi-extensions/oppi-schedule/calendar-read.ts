// What the server says of a range of days, for the calendar and for the card of a day folded in it.

import type { EpochMs, ThingId } from "@earendil-works/pi-roam/v1";
import { useAction } from "@earendil-works/pi-roam/v1/web";
import { useEffect, useRef } from "react";
import { type Known, known as knownOf } from "./calendar-items.ts";
import type { Day } from "./layout.ts";
import type { SchedulesProps } from "./schedules-view.tsx";

/**
 * Hands on what is known of `days`, now and with every change, and answers why it can't; `of` one schedule alone, `days`
 * undefined: nothing yet. One request is out at a time. What is wanted meanwhile is asked when it is back, and of that the newest
 * only: a held key turns many pages, and every run changes the revision.
 */
export function useCalendar(held: SchedulesProps["held"], days: readonly Day[] | undefined, hand: (known: Known) => void, of?: ThingId): string | undefined {
  const read = held.can.read;
  const loading = useAction(held);
  const line = useRef<{ out: boolean; next: (() => Promise<void>) | undefined }>({ out: false, next: undefined });
  // biome-ignore lint/correctness/useExhaustiveDependencies: the revision says when to read again
  useEffect(() => {
    if (read === undefined || days === undefined) return;
    const turns = line.current;
    turns.next = async () => {
      const result = await loading.overlap((ctx) => read.calendar({ days: [...days.map(({ start }) => start as EpochMs), days.at(-1)!.end as EpochMs], ...(of === undefined ? {} : { of }) }, ctx));
      if (result.kind === "done") hand(knownOf(result.value, days, Date.now()));
    };
    if (turns.out) return;
    turns.out = true;
    void (async () => {
      while (turns.next !== undefined) {
        const next = turns.next;
        turns.next = undefined;
        await next();
      }
      turns.out = false;
    })();
  }, [held.data.revision, read, days?.[0]!.start, days?.at(-1)!.end, of]);
  return loading.error;
}
