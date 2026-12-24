// Every provider its reader manages: what is left of each limit, when it resets, or why nothing shows.

import { Button, ButtonLink, Heading, Meter, Text } from "@earendil-works/elanor-react";
import { AddThing, type AppProps, ErrorIcon, ErrorLine, HistoryIcon, InfoIcon, MonitoringIcon, NotAvailable, useLinks, useMessages, WarningIcon } from "@earendil-works/pi-roam/v1/web";
import { ProviderMark } from "@earendil-works/pi-roam/v1/web/providers";
import { TitledPage } from "@earendil-works/pi-roam/v1/web/things";
import { useId, useLayoutEffect, useState } from "react";
import type { ProviderUsage, Reading, Window } from "./contract.ts";
import { lacksSignIn, messages, wordsOf } from "./messages.ts";
import { hasReset, isShort, leftOf, paceOf } from "./pace.ts";
import styles from "./usage.module.css";
import { useUsage } from "./use-usage.ts";
import { budgetOf, moment, money, paceWord, percent, resetOf } from "./words.ts";

const EVERY_MS = 60_000;
const DEFAULTS = { kind: "default" } as const;

export function UsageView({ focus }: AppProps) {
  const { t } = useMessages(messages);
  const links = useLinks();
  // It shows no place: one named in its address goes to where it is shown.
  useLayoutEffect(() => {
    if (focus !== null) links.replace(focus, DEFAULTS);
  }, [focus, links]);
  if (focus !== null) return null;
  return (
    <main className={styles.page} data-usage-page="">
      <TitledPage Icon={MonitoringIcon} title={t("usage")} subtitle={t("subtitle")}>
        <Providers />
      </TitledPage>
    </main>
  );
}

function Providers() {
  const { t } = useMessages(messages);
  const { hold, providers, error, now, refresh } = useUsage(EVERY_MS);
  if (hold === "unavailable") return <NotAvailable />;
  if (providers === undefined) return error === undefined ? <Text className={styles.line} role="status">{t("loading")}</Text> : <ErrorLine text={error} />;
  if (providers.length === 0) return <Text className={styles.legend}>{t("none")}</Text>;
  const paced = providers.some(({ usage: { reading } }) => reading?.windows.some((window) => paceOf(window, reading.at) !== undefined));
  // Whose usage shows comes first; each part stays by name.
  const sorted = [...providers.filter(({ usage }) => usage.reading !== null), ...providers.filter(({ usage }) => usage.reading === null)];
  return (
    <>
      <ErrorLine text={error} />
      <ul className={styles.providers}>
        {sorted.map((provider) => <Provider key={provider.provider} provider={provider} all={providers} now={now} onAdded={refresh} />)}
      </ul>
      {paced && <Text className={styles.legend}>{t("evenPace")}</Text>}
    </>
  );
}

type ProviderProps = { readonly provider: ProviderUsage; readonly all: readonly ProviderUsage[]; readonly now: number; readonly onAdded: () => void };

function Provider({ provider: shown, all, now, onAdded }: ProviderProps) {
  const { provider, workspace, kind, name, usage } = shown;
  const { t, locale } = useMessages(messages);
  const links = useLinks();
  const id = useId();
  const [signingIn, setSigningIn] = useState(false);
  const { state, reading } = usage;
  const said = state === "old" ? t("old", moment(reading.at, now, locale)) : wordsOf(t, shown, all, "here");
  const Icon = state === "failed" ? ErrorIcon : state === "signInAgain" ? WarningIcon : state === "old" ? HistoryIcon : InfoIcon;
  return (
    <li className={styles.provider} aria-labelledby={id} data-usage-provider={name} data-usage-state={state}>
      <div className={styles.head}>
        <ProviderMark kind={kind} name={name} />
        <Heading level={2} size={6} id={id} className={styles.name}>{name}</Heading>
      </div>
      {said !== "" && <p className={styles.said}><Icon /><span>{said}</span></p>}
      {state === "signInAgain" && <div><ButtonLink hierarchy="secondary" href={links.href({ kind: "thing", workspace, thing: provider }, { kind: "settings" })} aria-label={t("settingsOf", name)}>{t("openSettings")}</ButtonLink></div>}
      {lacksSignIn(shown, all) && <div><Button hierarchy="secondary" onClick={() => setSigningIn(true)}>{t("signIn", name)}</Button></div>}
      {signingIn && (
        <AddThing
          workspace={workspace}
          start={{ kind }}
          onAdded={() => {
            setSigningIn(false);
            onAdded();
          }}
          onClose={() => setSigningIn(false)}
        />
      )}
      {reading !== null && <Read reading={reading} now={now} />}
    </li>
  );
}

function Read({ reading, now }: { readonly reading: Reading; readonly now: number }) {
  const { t, locale } = useMessages(messages);
  return (
    <>
      {reading.windows.map((window) => <Limit key={window.key} window={window} at={reading.at} now={now} />)}
      {reading.balance !== null && <p className={styles.fact}>{t("balance", money(reading.balance, locale))}</p>}
      {reading.note !== null && <p className={styles.line}>{reading.note}</p>}
    </>
  );
}

function Limit({ window, at, now }: { readonly window: Window; readonly at: number; readonly now: number }) {
  const { t, locale } = useMessages(messages);
  const reset = resetOf(window, now, t, locale);
  // What was left before the reset is no longer true.
  if (hasReset(window, now)) return <div className={styles.limit}><div className={styles.top}><span>{window.title}</span></div><p className={styles.line}>{reset}</p></div>;
  const pace = paceOf(window, at);
  const left = t("left", percent(leftOf(window), locale));
  const word = paceWord(window, pace, t);
  const below = [word, budgetOf(window, pace, t, locale), reset].filter(Boolean);
  return (
    <Meter.Root className={styles.limit} value={leftOf(window)} semantic={isShort(window, pace) ? "negative" : pace?.status === "behind" ? "warning" : "neutral"} getAriaValueText={() => [left, ...below].join(", ")} data-usage-limit={window.key}>
      <div className={styles.top}>
        <Meter.Label>{window.title}</Meter.Label>
        <Meter.Value>{() => left}</Meter.Value>
      </div>
      <div className={styles.bar}>
        <Meter.Track><Meter.Indicator /></Meter.Track>
        {pace !== undefined && <span className={styles.even} style={{ insetInlineStart: `${pace.even}%` }} aria-hidden="true" data-usage-even="" />}
      </div>
      {below.length > 0 && (
        <p className={styles.line} aria-hidden="true">
          {pace?.status === "behind" && word !== "" && <WarningIcon />}
          <span>{below.join(" · ")}</span>
        </p>
      )}
    </Meter.Root>
  );
}
