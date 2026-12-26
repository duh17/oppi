// "Pair a phone": the code to scan, made at the press and kept nowhere but in this component. It goes at once when a device
// used it, when it ran out, when another took its place, and with the page.

import { Button, CopyButton, Link, Text } from "@earendil-works/elanor-react";
import { ErrorLine, type Held, PageConnection, plugin, useAction, useHeld, useMessages, usePageSlot, useRegistry } from "@earendil-works/pi-roam/v1/web";
import { QrCode } from "@earendil-works/pi-roam/v1/web/things";
import { type ReactNode, useEffect, useLayoutEffect, useRef, useState } from "react";
import { messages } from "../phone/messages.ts";
import { APP_STORE, PhoneAddress, PhonePairing } from "./contract.ts";
import styles from "./pairing.module.css";

/** Which code was shown last and where, by its number, never the code: when Oppi starts anew under it, that place can say that it is gone. */
const Shown = plugin("oppi.mobile").pageSlot<{ readonly where: string; readonly code: string }>("code-shown", { initial: { where: "", code: "" } });

const READ = ["devices", "code"] as const;
const NOW = ["now"] as const;
type PairingHeld = Held<typeof PhonePairing, typeof READ>;

export function PairPart() {
  const { t } = useMessages(messages);
  const address = useHeld(PhoneAddress, {}, NOW);
  const hold = useHeld(PhonePairing, {}, READ);
  if (address.kind !== "ready" || hold.kind !== "ready") return null;
  const more = Boolean(hold.held.data.devices?.length);
  return <Pair again={t("pairNew")} first={t(more ? "pairShowMore" : "pairShow")} held={hold.held} notYou={t("pairUsed")} ready={address.held.data.now.url !== null} />;
}

type Made = { readonly code: string; readonly link: string; readonly until: number };
type PairProps = {
  readonly held: PairingHeld;
  /** Whether there is an address for a code. */
  readonly ready: boolean;
  /** The button's words before there was a code, and after. */
  readonly first: string;
  readonly again: string;
  /** What to do about a paired device that isn't theirs. */
  readonly notYou: string;
  /** The session of the card in a chat. What became of a code is told by the card that showed it alone: the next one is about something else. */
  readonly session?: string;
  /** What stands under a code while it shows, and once a device is paired by it. */
  readonly note?: string;
  readonly after?: ReactNode;
};

export function Pair({ held, ready, first, again, notYou, session, note, after }: PairProps) {
  const { t } = useMessages(messages);
  const action = useAction(held);
  const { code: now, devices } = held.data;
  const [made, setMade] = useState<Made>();
  const [seen, setSeen] = useState("");
  const [ranOut, setRanOut] = useState(false);
  const where = session ?? "page";
  const [slot, setSlot] = usePageSlot(Shown);
  const before = slot.where === where ? slot.code : "";
  const setBefore = (code: string) => setSlot({ where, code });
  const connection = useRegistry(PageConnection);
  const online = connection === undefined || connection === "connected";
  const live = made !== undefined && now?.code === made.code && now.state === "open";
  // Until the page has heard of the code it just made, it is taken to be there.
  const over = !online || (made !== undefined && !live && (seen === made.code || now?.code === made.code));
  useEffect(() => {
    if (live) setSeen(made.code);
  }, [live, made]);
  // Gone from the page's memory too, not only from sight.
  useEffect(() => {
    if (over && made !== undefined && made.link !== "") setMade({ ...made, link: "" });
  }, [over, made]);
  const make = async () => {
    const result = await action.run((ctx) => held.plain.newCode(ctx));
    if (result.kind !== "done") return;
    setRanOut(false);
    setMade(result.value);
    setBefore(result.value.code);
  };
  const hide = () => {
    setMade(undefined);
    setBefore("");
  };
  const shows = live && online && made.link !== "" && !ranOut;
  /** What the code shown here came to; on the page it stays true once that was drawn anew. */
  const its = shows || now === null || now.code !== (made?.code ?? (session === undefined ? before : undefined)) ? undefined : now;
  const words = (() => {
    if (shows) return undefined;
    if (!online) return before === "" ? undefined : t("pairOffline");
    if (ranOut) return t("pairExpired");
    if (its?.state === "waiting") return t("pairWaits", its.name);
    if (its?.state === "paired") return `${t("pairDone", its.name)} ${notYou}`;
    if (its?.state === "declined") return t("pairDeclined", its.name);
    if (its?.state === "gone") return t("pairExpired");
    if (before !== "" && before !== now?.code) return t("pairGone");
    // Made in another tab, or here before the page was loaded again.
    return now?.state === "open" ? t("pairElsewhere") : undefined;
  })();
  return (
    <section className={styles.part} data-oppi-pair="">
      <output aria-live="polite" className={styles.outcome} data-oppi-code-state={now?.state ?? ""}>{words}</output>
      {its?.state === "paired" ? after : null}
      {shows ? (
        <Code
          key={made.code}
          made={made}
          note={note}
          onHide={hide}
          onNew={() => void make()}
          onOver={() => {
            setMade(undefined);
            setRanOut(true);
          }}
          pending={action.pending}
        />
      ) : (
        <Button className={styles.start} data-oppi-new-code="" disabled={!ready || !online || devices === null} onClick={() => void make()} pending={action.pending}>
          {words !== undefined ? again : first}
        </Button>
      )}
      {ready && devices !== null ? null : <Text className={styles.muted}>{t(devices === null ? "pairLocked" : "pairFirst")}</Text>}
      <ErrorLine text={action.error} />
    </section>
  );
}

const clock = (ms: number) => `${Math.floor(ms / 60_000)}:${String(Math.floor(ms / 1000) % 60).padStart(2, "0")}`;

function Code({ made, note, pending, onNew, onHide, onOver }: { readonly made: Made; readonly note: string | undefined; readonly pending: boolean; readonly onNew: () => void; readonly onHide: () => void; readonly onOver: () => void }) {
  const { t } = useMessages(messages);
  const [left, setLeft] = useState(() => made.until - Date.now());
  const [stuck, setStuck] = useState(false);
  const over = useRef(onOver);
  over.current = onOver;
  useEffect(() => {
    const timer = setInterval(() => {
      const now = made.until - Date.now();
      if (now <= 0) over.current();
      else setLeft(now);
    }, 500);
    return () => clearInterval(timer);
  }, [made]);
  return (
    <div className={styles.card} data-oppi-code="">
      <Scan label={t("pairCode")} text={made.link} />
      <div className={styles.beside}>
        <Text>{t("pairHow")}</Text>
        <Text><Link href={APP_STORE} rel="noreferrer" target="_blank">{t("pairStore")}</Link></Text>
        <Text className={styles.says}>{t("pairWarning")}</Text>
        <Text className={styles.muted} data-oppi-left=""><span role="timer">{t("pairLeft", clock(Math.max(0, left)))}</span></Text>
        <div className={styles.acts}>
          <Button data-oppi-new-code="" hierarchy="secondary" onClick={onNew} pending={pending}>{t("pairNew")}</Button>
          <Button data-oppi-hide="" hierarchy="secondary" onClick={onHide}>{t("pairHide")}</Button>
          <Button aria-expanded={stuck} data-oppi-stuck="" hierarchy="tertiary" onClick={() => setStuck(!stuck)}>{t("pairCantScan")}</Button>
        </div>
        {stuck ? (
          <div className={styles.words}>
            <Text className={styles.muted}>{t("pairLink")}</Text>
            <CopyButton className={styles.start} data-oppi-link="" hierarchy="secondary" value={() => made.link}>{t("pairCopy")}</CopyButton>
          </div>
        ) : null}
        {note === undefined ? null : <Text className={styles.muted}>{note}</Text>}
      </div>
    </div>
  );
}

/** An invite is a long text, so its code has more than a hundred squares on a side: a phone reads it at arm's length from about this size on. */
const SCAN_PX = 400;
const LEAST_PX = 280;
/** What a list that scrolls fades out at its two ends, with the edge of the window's own bars (`.qr`'s scroll margins). */
const FADED_PX = 112;
/** How often, and how many times, the code is brought into sight again (`Scan`). */
const AGAIN_MS = 200;
const AGAIN = 5;
/** How much further each time: a chat undoes a move to where it came back from last. */
const FURTHER_PX = 3;
/** What the person does to go somewhere else on the page. */
const THEIRS = ["wheel", "touchstart", "pointerdown", "keydown"] as const;
/** What `element` scrolls in. */
const scrollerOf = (element: Element): Element => {
  for (let at = element.parentElement; at !== null; at = at.parentElement) if (/auto|scroll/.test(getComputedStyle(at).overflowY)) return at;
  return document.documentElement;
};
/**
 * The code to scan, at least `wanted` pixels wide where there is room and else as large as the room, in Roam's white edge. Each
 * square is a whole number of the screen's own dots, so all are alike and sharp. All of it is in sight once it shows.
 */
export function Scan({ text, label, wanted = SCAN_PX }: { readonly text: string; readonly label: string; readonly wanted?: number }) {
  const own = useRef<HTMLDivElement>(null);
  const [side, setSide] = useState(wanted);
  useLayoutEffect(() => {
    const around = own.current?.parentElement;
    const squares = own.current?.querySelector("svg")?.viewBox.baseVal.width;
    if (!around || !squares) return;
    const scroller = scrollerOf(around);
    const fit = () => {
      const { paddingInlineStart, paddingInlineEnd } = getComputedStyle(around);
      const width = around.clientWidth - Number.parseFloat(paddingInlineStart) - Number.parseFloat(paddingInlineEnd);
      const room = Math.min(width, scroller.clientHeight - FADED_PX);
      const dots = (px: number) => (px * devicePixelRatio) / squares;
      const whole = (dots: number) => (dots * squares) / devicePixelRatio;
      const wide = whole(Math.ceil(dots(wanted)));
      const fits = wide <= room ? wide : whole(Math.floor(dots(room)));
      const least = Math.min(LEAST_PX, wanted);
      setSide(fits >= least ? fits : Math.min(width, whole(Math.ceil(dots(least)))));
    };
    const watch = new ResizeObserver(fit);
    watch.observe(around);
    watch.observe(scroller);
    fit();
    return () => watch.disconnect();
  }, [text, wanted]);
  // A chat keeps its end in sight as something in it grows, which would push the code out at the top. It does so after the
  // first frame, so this comes after the second. Since Pi Roam 1.12 it also goes back to its end from a move that comes soon
  // after it noticed something grow, so for a second the code is brought back, until the person does something: where it is
  // in sight, nothing moves.
  useEffect(() => {
    let tries = 0;
    const show = () => {
      if (own.current === null) return;
      const scroller = scrollerOf(own.current);
      const from = scroller.scrollTop;
      own.current.scrollIntoView({ block: "nearest" });
      if (scroller.scrollTop < from) scroller.scrollTop -= FURTHER_PX * tries;
      tries += 1;
    };
    let frame = requestAnimationFrame(() => {
      frame = requestAnimationFrame(show);
    });
    const again = setInterval(() => (tries > AGAIN ? stop() : show()), AGAIN_MS);
    const stop = () => {
      cancelAnimationFrame(frame);
      clearInterval(again);
      for (const each of THEIRS) window.removeEventListener(each, stop, true);
    };
    for (const each of THEIRS) window.addEventListener(each, stop, { capture: true, passive: true });
    return stop;
  }, [text]);
  return <div className={styles.qr} data-oppi-scan="" ref={own} style={{ inlineSize: side }}><QrCode label={label} text={text} /></div>;
}
