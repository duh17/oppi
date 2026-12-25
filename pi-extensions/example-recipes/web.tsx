// A recipe on Pi Roam's own page: its text to edit, and a button that starts a chat about it.
import { Button, Stack, TextArea } from "@earendil-works/elanor-react";
import { defineFacet, Translations } from "@earendil-works/pi-roam/v1";
import { ErrorLine, MenuBookIcon, type ThingViewProps, thingPage, useAction, useLinks, useMessages } from "@earendil-works/pi-roam/v1/web";
import { useState } from "react";
import { messages, Recipe, RecipeView } from "./contract.ts";

export default defineFacet((_host, self) => {
  thingPage(self, Recipe, {
    title: messages.message("recipe"),
    icon: MenuBookIcon,
    views: [{ id: RecipeView, title: messages.message("recipe"), area: "main", component: RecipeScreen, read: ["text"] }],
  });
  self.contribute(Translations, messages.translations);
});

function RecipeScreen({ held }: ThingViewProps<typeof Recipe, ["text"]>) {
  const { t } = useMessages(messages);
  const links = useLinks();
  const action = useAction(held);
  const [draft, setDraft] = useState<string>();
  const { write } = held.can; // undefined for who may only read
  const cook = async () => {
    const done = await action.run((ctx) => write!.cook({}, ctx));
    if (done.kind === "done") links.open({ kind: "workspace", workspace: done.value });
  };
  return (
    <Stack gap="small">
      <TextArea aria-label={t("recipe")} rows={16} readOnly={write === undefined} value={draft ?? held.data.text} onValueChange={(text) => setDraft(String(text))} />
      {write !== undefined && (
        <>
          <Button hierarchy="secondary" disabled={draft === undefined} pending={action.pending} onClick={() => void action.run((ctx) => write.setText({ text: draft! }, ctx)).then((done) => done.kind === "done" && setDraft(undefined))}>{t("save")}</Button>
          <Button hierarchy="primary" disabled={draft !== undefined} pending={action.pending} onClick={() => void cook()}>{t("cook")}</Button>
        </>
      )}
      <ErrorLine text={action.error} />
    </Stack>
  );
}
