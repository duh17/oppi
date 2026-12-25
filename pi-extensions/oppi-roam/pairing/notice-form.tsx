// The buttons of "New device" in Roam's Inbox. Roam's own form puts Decline first, which here would only close the entry
// (`notices.ts`) and could be taken for "keep it out": so there are the two that say what they do.

import { Button, Stack } from "@earendil-works/elanor-react";
import { ErrorLine, type RequestFormProps, useMessages } from "@earendil-works/pi-roam/v1/web";
import { messages } from "../phone/messages.ts";

type Answer = { readonly done: "It's mine" | "Unpair" };

export function NoticeForm({ canAnswer, pending, failed, answer }: RequestFormProps<{ readonly device: string; readonly at: string }, Answer>) {
  const { t } = useMessages(messages);
  if (!canAnswer) return null;
  return (
    <Stack align="stretch" gap="small">
      <ErrorLine text={failed ? t("pairedFailed") : undefined} />
      <Stack direction="row" gap="small">
        <Button data-oppi-mine="" disabled={pending} onClick={() => void answer({ done: "It's mine" })}>{t("pairedMine")}</Button>
        <Button data-oppi-not-mine="" disabled={pending} hierarchy="secondary" onClick={() => void answer({ done: "Unpair" })}>{t("deviceUnpair")}</Button>
      </Stack>
    </Stack>
  );
}
