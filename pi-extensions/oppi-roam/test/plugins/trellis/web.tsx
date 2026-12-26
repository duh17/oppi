import { defineFacet, plugin, Translations } from "@earendil-works/pi-roam/v1";
import { type Command, command, useCommand } from "@earendil-works/pi-roam/v1/web";
import { useEffect, useState } from "react";

const PageParts = plugin("oppi.mobile").registry<readonly unknown[], unknown>("page-parts", { version: 1 });
const trellis = plugin("acme.trellis");
const messages = trellis.messages({ en: { climb: "Climb" } });
const Climb: Command = { id: trellis.id("climb"), title: messages.message("climb") };

type Props = { readonly thing: string; readonly pencilOnly: boolean | undefined; readonly onPencil: (heard: (gesture: string) => void) => () => void; readonly run: (command: string) => boolean };
/** Shows all it is given, and has a command of its own. */
function Vine({ thing, pencilOnly, onPencil, run }: Props) {
  const [gestures, setGestures] = useState("");
  const [climbed, setClimbed] = useState(0);
  useCommand(Climb, () => setClimbed((times) => times + 1));
  useEffect(() => onPencil((gesture) => setGestures((all) => `${all}${gesture} ${run(gesture === "squeeze" ? "acme.crates.none" : "acme.crates.weigh")};`)), [onPencil, run]);
  return <p data-vine={thing} data-only={String(pencilOnly)} data-gestures={gestures} data-climbed={climbed} />;
}
function Broken(): never {
  throw new Error("The vine broke.");
}

/** Throws at each gesture, before the others hear of it. */
function Thorn({ onPencil }: Props) {
  useEffect(() => onPencil(() => { throw new Error("Ouch."); }), [onPencil]);
  return null;
}

const CRATE = "acme.crates.crate";
export default defineFacet((_host, self) => {
  self.contribute(Translations, messages.translations);
  command(self, Climb);
  self.contribute(PageParts, [
    { kind: CRATE, component: Thorn },
    { kind: CRATE, shown: ["acme.crates.weigh", "acme.crates.none"] },
    { kind: CRATE, component: Vine, style: "[data-crate] { outline: 7px solid red; }" },
    { kind: CRATE, component: Broken },
    { kind: "pi.canvas.board", style: "body { outline: 9px solid red; }" },
    { kind: CRATE, get style(): string { throw new Error("no"); } },
    ...[null, {}, { kind: CRATE }, { kind: CRATE, style: 7 }, { kind: CRATE, shown: "acme.trellis.climb" }, { kind: CRATE, shown: ["acme.trellis.climb", 7] }, { kind: 1, component: Vine }],
  ]);
});
