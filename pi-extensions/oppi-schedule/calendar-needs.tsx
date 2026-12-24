// What needs somebody but stands above or below what is seen of the hours: a small line at that edge, which goes there.

import { ArrowDownwardIcon, ArrowUpwardIcon, useMessages } from "@earendil-works/pi-roam/v1/web";
import { type RefObject, useCallback, useLayoutEffect, useState } from "react";
import styles from "./calendar.module.css";
import { messages } from "./messages.ts";

/** Where one stands, in the hours' pixels, and on which day under which name: one that goes on past midnight has it on both. */
export type Need = { readonly id: string; readonly day: string; readonly top: number; readonly bottom: number };
/** Less than this of it is seen as good as nothing. */
const SEEN = 12;
type Hidden = { readonly above: readonly Need[]; readonly below: readonly Need[] };
const NONE: Hidden = { above: [], below: [] };
const isSame = (one: Need | undefined, other: Need | undefined) => one?.id === other?.id && one?.day === other?.day;

/** Which of `needs`, in order, are out of sight in `scroller`, whose `top` stays above the hours; and to look again. */
export function useHidden(needs: readonly Need[], scroller: RefObject<HTMLElement | null>, top: RefObject<HTMLElement | null>): { hidden: Hidden; look: () => void } {
  const [hidden, setHidden] = useState(NONE);
  const look = useCallback(() => {
    const { scrollTop, clientHeight } = scroller.current!;
    const until = scrollTop + clientHeight - top.current!.offsetHeight;
    const above = needs.filter(({ bottom }) => bottom < scrollTop + SEEN);
    const below = needs.filter(({ top }) => top > until - SEEN);
    setHidden((before) => (before.above.length === above.length && before.below.length === below.length && isSame(before.above.at(-1), above.at(-1)) && isSame(before.below[0], below[0]) ? before : { above, below }));
  }, [needs, scroller, top]);
  useLayoutEffect(() => {
    look();
    const observer = new ResizeObserver(look);
    observer.observe(scroller.current!);
    return () => observer.disconnect();
  }, [look, scroller]);
  return { hidden, look };
}

/** Goes to the nearest of `needs`, so what was hidden behind it comes next. */
export function Needs({ needs, edge, scroller }: { readonly needs: readonly Need[]; readonly edge: "above" | "below"; readonly scroller: RefObject<HTMLElement | null> }) {
  const { t } = useMessages(messages);
  const to = edge === "above" ? needs.at(-1) : needs[0];
  if (to === undefined) return null;
  const go = () => {
    const run = scroller.current?.querySelector<HTMLElement>(`[data-key="${CSS.escape(to.id)}"][data-at^="${to.day}T"]`);
    run?.focus({ preventScroll: true });
    run?.scrollIntoView({ block: "center" });
  };
  return (
    <button type="button" className={styles.needs} data-edge={edge} onClick={go}>
      {edge === "above" ? <ArrowUpwardIcon /> : <ArrowDownwardIcon />}
      {t(edge === "above" ? "aboveNeed" : "belowNeed", needs.length)}
    </button>
  );
}
