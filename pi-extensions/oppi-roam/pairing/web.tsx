// The page "Oppi" on Roam's page: a row in Pi's Settings (This Pi, the owners' group) and what it opens, an app of its own
// that no list of apps offers, as Roam's own Plugins page is one.

import { Heading, Text } from "@earendil-works/elanor-react";
import type { FacetSelf } from "@earendil-works/pi-roam/v1";
import { type AppProps, appView, ErrorLine, homePath, NotAvailable, PiSettings, useHeld, useLinkHref, useLinks, useMe, useMessages, ValueRow } from "@earendil-works/pi-roam/v1/web";
import { useLayoutEffect, useState } from "react";
import { messages } from "../phone/messages.ts";
import { oppiMobile } from "../plugin.ts";
import { AddressPart } from "./address.tsx";
import { AlertsPart } from "./alerts.tsx";
import { card } from "./card.tsx";
import { OppiPage, PhoneAddress, PhonePairing } from "./contract.ts";
import { DevicesPart } from "./devices.tsx";
import { ExtrasPart } from "./extras.tsx";
import { PairPart } from "./pair.tsx";
import styles from "./pairing.module.css";
import { PhoneIcon } from "./phone-icon.tsx";
import { WritingPart } from "./writing.tsx";

export function pairingPage(self: FacetSelf): void {
  self.contribute(PiSettings, [{ slot: "this-pi", part: oppiMobile.id("setup"), order: 20, component: OppiRow }]);
  appView(self, { id: OppiPage, title: messages.message("oppiTitle"), icon: PhoneIcon, component: OppiView, listed: false });
  card(self);
}

const NOW = ["now"] as const;
const DEVICES = ["devices"] as const;
/** Only whether it is given. */
const NOTHING = [] as const;

/**
 * Its row in Pi's Settings: how many devices there are, or that there is something to do. Every owner sees these rows; this
 * one is drawn once it is known to be the machine's owner's.
 */
function OppiRow() {
  const { t } = useMessages(messages);
  const href = useLinkHref();
  const address = useHeld(PhoneAddress, {}, NOW);
  const pairing = useHeld(PhonePairing, {}, DEVICES);
  if (pairing.kind === "loading" || pairing.kind === "unavailable") return null;
  const count = pairing.kind === "ready" ? (pairing.held.data.devices?.length ?? 0) : undefined;
  const value = count ? t("oppiPhones", count) : address.kind === "ready" && address.held.data.now.url === null ? t("oppiNotSetUp") : undefined;
  return <ValueRow data={{ "data-oppi-row": "" }} Icon={PhoneIcon} href={href(homePath([], OppiPage))} label={t("oppiTitle")} value={value} />;
}

const DEFAULTS = { kind: "default" } as const;

/** The page. It shows no place or thing: an address that names one goes to where that shows. */
function OppiView({ focus }: AppProps) {
  const { t } = useMessages(messages);
  const links = useLinks();
  const me = useMe();
  /** Why it can't be used from here, as inside the app. */
  const [refused, setRefused] = useState<string>();
  const owner = me?.kind === "person" && me.owner;
  const theirs = useHeld(PhonePairing, owner ? {} : undefined, NOTHING);
  useLayoutEffect(() => {
    if (focus !== null) links.replace(focus, DEFAULTS);
  }, [focus, links]);
  if (focus !== null || me === null || me === undefined) return null;
  if (!owner) return <NotAvailable />;
  if (theirs.kind === "loading") return null;
  /** An owner, but not the one phones act as; without a reason, Oppi isn't there now. */
  const why = theirs.kind === "unavailable" ? (theirs.why ?? t("oppiGone")) : undefined;
  return (
    <div className={styles.app}>
      <div className={styles.page} data-oppi-page="">
        <div className={styles.head}>
          <Heading className={styles.title} level={2}>{t("oppiTitle")}</Heading>
          {why === undefined ? <Text className={styles.muted}>{t("oppiLine")}</Text> : null}
        </div>
        {why !== undefined ? (
          <Text data-oppi-not-yours="">{why}</Text>
        ) : refused === undefined ? (
          <>
            <AddressPart onAnswer={setRefused} />
            <DevicesPart />
            <PairPart />
            <AlertsPart />
            <WritingPart />
            <ExtrasPart />
          </>
        ) : (
          <ErrorLine text={refused} />
        )}
      </div>
    </div>
  );
}
