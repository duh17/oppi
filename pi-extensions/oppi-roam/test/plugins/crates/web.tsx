import { Button, Heading } from "@earendil-works/elanor-react";
import { defineFacet, Translations } from "@earendil-works/pi-roam/v1";
import { type Command, command, navigate, redirect, ShapesIcon, SheetFrame, type ThingViewProps, thingPage, useCommand, useLinks, useSheet } from "@earendil-works/pi-roam/v1/web";
import { TitleBarItem } from "@earendil-works/pi-roam/v1/web/chrome";
import { useState } from "react";
import { Crate, crates, CrateView, messages } from "./contract.ts";

const Weigh: Command = { id: crates.id("weigh"), title: messages.message("weigh") };

export default defineFacet((_host, self) => {
  self.contribute(Translations, messages.translations);
  command(self, Weigh);
  thingPage(self, Crate, { title: messages.message("crate"), icon: ShapesIcon, views: [{ id: CrateView, title: messages.message("crate"), area: "main", component: CrateScreen, read: ["links"] }] });
});

/** The page's own ways to move, for the test: a plugin may use them anywhere. */
Object.assign(globalThis, { crates: { navigate, redirect } });

/** A list of links, a form in a sheet, a command and a button in Roam's bar. */
function CrateScreen({ workspace, thing, held }: ThingViewProps<typeof Crate, ["links"]>) {
  const links = useLinks();
  const sheet = useSheet();
  const [weighed, setWeighed] = useState(0);
  const [saved, setSaved] = useState("");
  useCommand(Weigh, () => setWeighed((times) => times + 1));
  return (
    <div data-crate={thing} data-weighed={weighed} data-saved={saved}>
      <TitleBarItem><button type="button" data-sort="">Sort</button></TitleBarItem>
      <Heading level={1}>Crates</Heading>
      <Button hierarchy="primary" onClick={() => sheet.open("new")} data-main="">New label</Button>
      <ul>
        {held.data.links.split("\n").filter(Boolean).map((href) => <li key={href}><a href={href}>{href}</a></li>)}
      </ul>
      <button type="button" data-open-place="" onClick={() => links.open({ kind: "workspace", workspace })}>Its project</button>
      {sheet.isOpen("new") && (
        <SheetFrame title="New label" onClose={sheet.close}>
          <form onSubmit={(event) => { event.preventDefault(); setSaved(String(new FormData(event.currentTarget).get("label"))); sheet.close(); }}>
            <label>Label <input name="label" defaultValue="Pears" /></label>
            <Button type="submit" hierarchy="primary" data-main="">Save</Button>
          </form>
        </SheetFrame>
      )}
    </div>
  );
}
