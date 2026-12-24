// The tightest limit as one row of the coding sidebar, below Search. Nothing to say: no row.

import { ButtonLink } from "@earendil-works/elanor-react";
import { HistoryIcon, homePath, MonitoringIcon, useLinkHref, useMessages, WarningIcon } from "@earendil-works/pi-roam/v1/web";
import { UsageApp } from "./contract.ts";
import { messages } from "./messages.ts";
import { leftOf, tightest } from "./pace.ts";
import styles from "./usage.module.css";
import { useUsage } from "./use-usage.ts";
import { moment, paceWord, percent } from "./words.ts";

/** The sidebar is there all day: it asks the providers less often than the page. */
const EVERY_MS = 5 * 60_000;

export function UsageRow() {
  const { t, locale } = useMessages(messages);
  const href = useLinkHref();
  const { providers, now } = useUsage(EVERY_MS);
  const tight = tightest(providers ?? [], now);
  if (tight === undefined) return null;
  const { provider, window, pace, reading, old } = tight;
  const left = t("left", percent(leftOf(window), locale));
  const Icon = old ? HistoryIcon : pace?.status === "behind" ? WarningIcon : MonitoringIcon;
  const said = [t("rowName", provider.name, window.title, left), paceWord(window, pace, t), old ? t("rowOld", moment(reading.at, now, locale)) : ""].filter(Boolean).join(", ");
  return (
    <ButtonLink hierarchy="tertiary" iconStart={<Icon />} href={href(homePath([], UsageApp))} aria-label={said} title={said} data-usage-row="">
      <span className={styles.row}>
        <span className={styles.rowName}>{provider.name}</span>
        <span className={styles.rowLeft}>{left}</span>
      </span>
    </ButtonLink>
  );
}
