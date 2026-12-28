// The page of a board as the app shows it: pen and fingers (`board.ts`), what the pen's gestures do, and two kinds of
// commands, which stand in the app's menu: the other boards of the chat, and Clear. `page/parts.tsx` renders all of it, as
// it does for any plugin, and only there; on the desktop this file does nothing.

import { contribute, type FacetHost, type PiRoamPrincipal, type ThingListRow } from "@earendil-works/pi-roam/v1";
import { BoardKind } from "@earendil-works/pi-roam/v1/canvas";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { type Command, type Target, useCommand, useLinks, useLocate, useThings } from "@earendil-works/pi-roam/v1/web";
import { Commands } from "@earendil-works/pi-roam/v1/web/kit";
import { useEffect, useEffectEvent, useMemo, useState } from "react";
import type { PagePart, PagePartProps } from "../page/parts.tsx";
import { messages } from "../phone/messages.ts";
import { oppiMobile } from "../plugin.ts";
import { clearButton, COMMANDS, hands, STYLE, toolNow } from "./board.ts";

/** `destructive`: for the app's menu, as `docs/plugins.md` says. */
const Clear: Command & { readonly destructive: true } = { id: oppiMobile.id("canvas-clear"), title: messages.message("canvasClear"), destructive: true };
/** As many of the chat's other boards as the menu has, the newest first. */
const MOST = 20;

/** The commands there are now. They come and go, and Roam runs only those it was told of. */
let declared: readonly Command[] = [];
let tell: () => void = () => {};
const declare = (now: readonly Command[]): void => {
  declared = now;
  tell();
};

/** What the canvas adds to a board's page. */
export function canvasPart(host: FacetHost<PiRoamPrincipal>): PagePart {
  contribute(host, oppiMobile.id("canvas-commands"), (own) => {
    const commands = own.writable(declared);
    own.contribute(Commands, commands);
    tell = () => commands.set(declared);
  });
  return { kind: BoardKind.name, component: InApp, style: STYLE, shown: Object.values(COMMANDS) };
}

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
  const commands = useMemo(() => boards.map((board): Command => ({ id: oppiMobile.id(`canvas-open-${board.thing}`), title: messages.message("canvasOpen", board.name) })), [boards]);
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
