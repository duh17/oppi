// The card an agent opens in a chat with `oppi__setup__open`: what is missing on a phone's way to this Pi, then the code to
// scan and the devices that wait, made of the page's own parts and by the same objects. All of it is of this moment, never
// of the call: an old card in an old chat shows a button. The code shows at a press, in this tab alone. Somebody else who
// reads the chat sees one sentence.

import { ButtonLink, Heading, Text } from "@earendil-works/elanor-react";
import type { FacetSelf, SessionId } from "@earendil-works/pi-roam/v1";
import { ErrorLine, type Held, homePath, useHeld, useLinkHref, useMessages, useWorkspace } from "@earendil-works/pi-roam/v1/web";
import { toolCard } from "@earendil-works/pi-roam/v1/web/transcript";
import { useState } from "react";
import { messages } from "../phone/messages.ts";
import { AddressPart } from "./address.tsx";
import { OppiPage, PhoneAddress, PhoneAlerts, PhonePairing } from "./contract.ts";
import { Waits } from "./devices.tsx";
import { OPEN_TOOL, STATUS_TOOL } from "./help-contract.ts";
import { Pair } from "./pair.tsx";
import styles from "./pairing.module.css";

export function card(self: FacetSelf): void {
  toolCard(self, OPEN_TOOL, {
    describe: () => ({ kind: "tool", verb: messages.message("cardOpened") }),
    running: () => ({ kind: "tool", verb: messages.message("cardOpening") }),
    standalone: true,
    item: ({ call }) => (call.status === "done" ? <SetupCard session={call.session} /> : null),
  });
  toolCard(self, STATUS_TOOL, {
    describe: () => ({ kind: "tool", verb: messages.message("cardLooked") }),
    running: () => ({ kind: "tool", verb: messages.message("cardLooking") }),
  });
}

const INFO = ["info"] as const;
const NOW = ["now"] as const;
const READ = ["devices", "code", "waiting"] as const;
const RELAY = ["relay"] as const;

function SetupCard({ session }: { readonly session: SessionId }) {
  const { t } = useMessages(messages);
  const place = useWorkspace(session, INFO);
  const pairing = useHeld(PhonePairing, {}, READ);
  const name = place.kind === "ready" ? place.held.data.info.name : "";
  return (
    <section aria-label={t("cardTitle")} className={styles.chat} data-oppi-card="">
      <div className={styles.words}>
        <Heading className={styles.title} level={3}>{t("cardTitle")}</Heading>
        <Text className={styles.muted} data-oppi-card-by="">{name === "" ? t("cardByUnnamed") : t("cardBy", name)}</Text>
      </div>
      {pairing.kind === "ready" ? <Mine held={pairing.held} session={session} /> : pairing.kind === "failed" ? <ErrorLine text={pairing.error} /> : pairing.kind === "loading" ? null : (
        <Text data-oppi-not-yours="">{t(pairing.why === undefined ? "oppiGone" : "cardNotYours")}</Text>
      )}
    </section>
  );
}

/** For the machine's owner. `answer`: what the server said to this page, which may be one inside the app. */
function Mine({ held, session }: { readonly held: Held<typeof PhonePairing, typeof READ>; readonly session: SessionId }) {
  const { t } = useMessages(messages);
  const href = useLinkHref();
  const address = useHeld(PhoneAddress, {}, NOW);
  const [answer, setAnswer] = useState<{ readonly refused: string | undefined }>();
  const [broken, setBroken] = useState(false);
  const { devices, waiting } = held.data;
  if (answer?.refused !== undefined) return <Text data-oppi-refused="">{answer.refused}</Text>;
  const reached = address.kind === "ready" && address.held.data.now.url !== null;
  return (
    <>
      <AddressPart card onAnswer={(refused) => setAnswer((now) => (now !== undefined && now.refused === refused ? now : { refused }))} onBroken={setBroken} />
      {waiting.map((its) => <Waits held={held} its={its} key={its.approval} />)}
      {answer !== undefined && reached ? <Pair after={broken ? null : <Next />} again={t("cardShow")} first={t("cardShow")} held={held} notYou={t("cardNotYou")} note={t("cardOnlyYou")} ready session={session} /> : null}
      <div className={styles.foot}>
        <Text className={styles.muted}>{devices === null || devices.length === 0 ? "" : t("cardPaired", devices.length)}</Text>
        <ButtonLink data-oppi-card-settings="" density="compact" hierarchy="tertiary" href={href(homePath([], OppiPage))}>{t("cardSettings")}</ButtonLink>
      </div>
    </>
  );
}

/** Once a phone is paired: alerts, where they are turned on. */
function Next() {
  const { t } = useMessages(messages);
  const alerts = useHeld(PhoneAlerts, {}, RELAY);
  if (alerts.kind !== "ready") return null;
  return <Text data-oppi-next="">{t(alerts.held.data.relay === null ? "cardAlerts" : "alertsNext")}</Text>;
}
