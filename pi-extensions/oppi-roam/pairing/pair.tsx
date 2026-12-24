// "Pair a phone": the code to scan, made at the press and kept nowhere but in this component. It goes at once when a device
// used it, when it ran out, when another took its place, and with the page.

import { Button, ButtonLink, CopyButton, Text } from "@earendil-works/elanor-react";
import { ErrorLine, type Held, PageConnection, plugin, useAction, useHeld, useMessages, usePageSlot, useRegistry } from "@earendil-works/pi-roam/v1/web";
import { QrCode } from "@earendil-works/pi-roam/v1/web/things";
import { useEffect, useRef, useState } from "react";
import { messages } from "../phone/messages.ts";
import { APP_STORE, PhoneAddress, PhonePairing } from "./contract.ts";
import styles from "./pairing.module.css";

/** Which code this page showed last, by its number, never the code: when Oppi starts anew under it, the page can say that it is gone. */
const Shown = plugin("oppi.mobile").pageSlot<string>("code-shown", { initial: "" });

const READ = ["devices", "code"] as const;
const NOW = ["now"] as const;
type PairingHeld = Held<typeof PhonePairing, typeof READ>;

export function PairPart() {
  const address = useHeld(PhoneAddress, {}, NOW);
  const hold = useHeld(PhonePairing, {}, READ);
  if (address.kind !== "ready" || hold.kind !== "ready") return null;
  return <Pair held={hold.held} ready={address.held.data.now.url !== null} />;
}

type Made = { readonly code: string; readonly link: string; readonly until: number };

function Pair({ held, ready }: { readonly held: PairingHeld; readonly ready: boolean }) {
  const { t } = useMessages(messages);
  const action = useAction(held);
  const { code: now, devices } = held.data;
  const [made, setMade] = useState<Made>();
  const [seen, setSeen] = useState("");
  const [ranOut, setRanOut] = useState(false);
  const [before, setBefore] = usePageSlot(Shown);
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
  const words = (() => {
    if (shows) return undefined;
    if (!online) return before === "" ? undefined : t("pairOffline");
    if (ranOut) return t("pairExpired");
    // What a code came to stays true once this page was drawn anew.
    if (now !== null && now.code === (made?.code ?? before)) {
      if (now.state === "waiting") return t("pairWaits", now.name);
      if (now.state === "paired") return `${t("pairDone", now.name)} ${t("pairUsed")}`;
      if (now.state === "declined") return t("pairDeclined", now.name);
      if (now.state === "gone") return t("pairExpired");
    }
    if (before !== "" && before !== now?.code) return t("pairGone");
    // Made in another tab, or here before the page was loaded again.
    return now?.state === "open" ? t("pairElsewhere") : undefined;
  })();
  return (
    <section className={styles.part} data-oppi-pair="">
      <output aria-live="polite" className={styles.outcome} data-oppi-code-state={now?.state ?? ""}>{words}</output>
      {shows ? (
        <Code
          key={made.code}
          made={made}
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
          {t(words !== undefined ? "pairNew" : devices?.length ? "pairShowMore" : "pairShow")}
        </Button>
      )}
      {ready && devices !== null ? null : <Text className={styles.muted}>{t(devices === null ? "pairLocked" : "pairFirst")}</Text>}
      <ErrorLine text={action.error} />
    </section>
  );
}

const clock = (ms: number) => `${Math.floor(ms / 60_000)}:${String(Math.floor(ms / 1000) % 60).padStart(2, "0")}`;

function Code({ made, pending, onNew, onHide, onOver }: { readonly made: Made; readonly pending: boolean; readonly onNew: () => void; readonly onHide: () => void; readonly onOver: () => void }) {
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
      <div className={styles.qr}><QrCode label={t("pairCode")} text={made.link} /></div>
      <div className={styles.beside}>
        <Text>{t("pairHow")}</Text>
        <ButtonLink className={styles.start} density="compact" hierarchy="tertiary" href={APP_STORE} rel="noreferrer" target="_blank">{t("pairStore")}</ButtonLink>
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
      </div>
    </div>
  );
}
