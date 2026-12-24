// The readings on the page: asked for when it opens and every so often while somebody may look at it.

import { type Hold, useAction, useHeld } from "@earendil-works/pi-roam/v1/web";
import { useEffect, useEffectEvent, useState } from "react";
import { type ProviderUsage, UsageReader } from "./contract.ts";

const NOTHING = [] as const;

export type Shown = {
  readonly hold: Hold<typeof UsageReader>["kind"];
  /** None until the first answer. */
  readonly providers: readonly ProviderUsage[] | undefined;
  readonly error: string | undefined;
  readonly now: number;
  /** Asks now, as a provider has just been added. */
  readonly refresh: () => void;
};

export function useUsage(everyMs: number): Shown {
  const hold = useHeld(UsageReader, {}, NOTHING);
  const held = hold.kind === "ready" ? hold.held : undefined;
  const action = useAction(held);
  const [shown, setShown] = useState<{ readonly providers: readonly ProviderUsage[] | undefined; readonly now: number }>(() => ({ providers: undefined, now: Date.now() }));
  const ask = useEffectEvent(async (current: () => boolean) => {
    if (held === undefined) return;
    const answer = await action.overlap((ctx) => held.plain.read({}, ctx));
    if (current()) setShown(({ providers }) => ({ providers: answer.kind === "done" ? answer.value : providers, now: Date.now() }));
  });
  const ready = held !== undefined;
  const [round, setRound] = useState(0);
  useEffect(() => {
    if (!ready) return;
    let open = true;
    let last = 0;
    let asked = 0;
    const look = () => {
      if (document.hidden || Date.now() - last < everyMs) return;
      last = Date.now();
      const mine = (asked += 1);
      void ask(() => open && mine === asked);
    };
    look();
    // Oftener than it asks: a computer that slept, or a page that was hidden, is late.
    const timer = setInterval(look, 5_000);
    document.addEventListener("visibilitychange", look);
    return () => {
      open = false;
      clearInterval(timer);
      document.removeEventListener("visibilitychange", look);
    };
  }, [ready, everyMs, round]);
  return { hold: hold.kind, providers: shown.providers, error: hold.kind === "failed" ? hold.error : action.error, now: shown.now, refresh: () => setRound((count) => count + 1) };
}
