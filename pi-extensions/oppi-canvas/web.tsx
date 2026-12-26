// The plugin on the page of a board as the Oppi app shows it: pen and fingers (`board.ts`), what the pen's gestures do, and
// two kinds of commands, which stand in the app's menu: the other boards of the chat, and Clear. The Oppi plugin renders all
// of it, and only there; on the desktop this file does nothing.

import { contribute, defineFacet, type ThingListRow, Translations } from "@earendil-works/pi-roam/v1";
import { BoardKind } from "@earendil-works/pi-roam/v1/canvas";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { type Command, type Target, useCommand, useLinks, useLocate, useThings } from "@earendil-works/pi-roam/v1/web";
import { Commands } from "@earendil-works/pi-roam/v1/web/kit";
import { useEffect, useEffectEvent, useMemo, useState } from "react";
import { clearButton, COMMANDS, hands, STYLE, toolNow } from "./board.ts";
import { messages } from "./messages.ts";
import { PageParts, type PagePartProps } from "./oppi.ts";
import { canvas } from "./plugin.ts";

/** `destructive`: for the app's menu, as the README of `oppi-roam` says. */
const Clear: Command & { readonly destructive: true } = { id: canvas.id("clear"), title: messages.message("clear"), destructive: true };
/** As many of the chat's other boards as the menu has, the newest first. */
const MOST = 20;

/** The commands there are now. They come and go, and Roam runs only those it was told of. */
let declared: readonly Command[] = [];
let tell: () => void = () => {};
const declare = (now: readonly Command[]): void => {
  declared = now;
  tell();
};

export default defineFacet((host, self) => {
  self.contribute(Translations, messages.translations);
  self.contribute(PageParts, [{ kind: BoardKind.name, component: InApp, style: STYLE, shown: Object.values(COMMANDS) }]);
  contribute(host, canvas.id("commands"), (own) => {
    const commands = own.writable(declared);
    own.contribute(Commands, commands);
    tell = () => commands.set(declared);
  });
});

function InApp({ workspace, thing, pencilOnly, onPencil, run }: PagePartProps) {
  const isPencilOnly = useEffectEvent(() => pencilOnly === true);
  useEffect(() => hands(isPencilOnly), []);
  useEffect(
    () =>
      onPencil((gesture) => {
        if (gesture === "twoFingerTap") return void run(COMMANDS.undo);
        // The board has nothing of its own for a squeeze.
        const tool = toolNow();
        if (tool !== undefined) run(tool === "eraser" ? COMMANDS.pen : COMMANDS.eraser);
      }),
    [onPencil, run],
  );
  const boards = useOtherBoards(workspace, thing);
  const mayClear = useMayClear();
  const commands = useMemo(() => boards.map((board): Command => ({ id: canvas.id(`open-${board.thing}`), title: messages.message("open", board.name) })), [boards]);
  useEffect(() => {
    declare([...commands, ...(mayClear ? [Clear] : [])]);
    return () => declare([]);
  }, [commands, mayClear]);
  useCommand(Clear, mayClear ? () => clearButton()?.click() : undefined);
  return boards.map((board, at) => <Other key={board.thing} command={commands[at]!} target={{ kind: "thing", workspace, thing: board.thing }} />);
}

/** Opens another board, in the same page. */
function Other({ command, target }: { readonly command: Command; readonly target: Target }) {
  const links = useLinks();
  useCommand(command, () => links.open(target));
  return null;
}

const NONE: readonly ThingListRow[] = [];
/** The other boards of the chat this one lives in; none beside one that lives elsewhere. */
function useOtherBoards(workspace: PagePartProps["workspace"], thing: PagePartProps["thing"]): readonly ThingListRow[] {
  const place = useMemo<Target>(() => ({ kind: "workspace", workspace }), [workspace]);
  const located = useLocate(place);
  const isChat = located.kind === "ready" && located.path.at(-1)?.kind === SessionWorkspace.name;
  const list = useThings(workspace, { kind: BoardKind, from: "here" });
  const rows = isChat && list.kind === "ready" ? list.rows : NONE;
  return useMemo(() => rows.filter((row) => row.thing !== thing && row.letIn && !row.hidden).sort((a, b) => (a.thing < b.thing ? 1 : -1)).slice(0, MOST), [rows, thing]);
}

/** Whether the board's bar has Clear, which its style hides. */
function useMayClear(): boolean {
  const [may, setMay] = useState(false);
  useEffect(() => {
    const look = () => setMay(clearButton() !== null);
    const watch = new MutationObserver(look);
    watch.observe(document.body, { subtree: true, childList: true });
    look();
    return () => watch.disconnect();
  }, []);
  return may;
}
