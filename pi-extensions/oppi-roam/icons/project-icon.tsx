// What stands in place of the folder in a project's row: decorative, as Roam's own, for the name is always beside it.

import { FolderIcon, FolderOpenIcon, KeyboardArrowDownIcon, useAction, useHeld } from "@earendil-works/pi-roam/v1/web";
import type { RailRow } from "@earendil-works/pi-roam/v1/web/coding";
import { type ReactNode, useEffect, useState } from "react";
import { ProjectIcons } from "./contract.ts";
import { drawingOf } from "./drawings.tsx";
import styles from "./icons.module.css";

const READ = ["projects"] as const;
/** Only its calls. */
const NOTHING = [] as const;
/** The icons this person sees, the same for everybody on the page who asks. */
const useProjectIcons = () => useHeld(ProjectIcons, {}, READ);
export type IconsHeld = Extract<ReturnType<typeof useProjectIcons>, { readonly kind: "ready" }>["held"];

/** The pictures this page has read, by their id, which names their content. */
const pictures = new Map<string, string>();
/** Far more than one page shows. */
const KEPT = 500;

export const ProjectIcon = ({ row }: { readonly row: RailRow }) =>
  // Only on the way to a project inside, which always shows.
  row.kind === "workspace" && row.presence.kind === "inert" ? <FolderOpenIcon /> : <IconOf workspace={row.workspace} />;

function IconOf({ workspace }: { readonly workspace: string }) {
  const hold = useProjectIcons();
  const icon = hold.kind === "ready" ? hold.held.data.projects?.find(({ project }) => project === workspace)?.icon : undefined;
  if (!icon) return <Folder />;
  if (icon.kind === "emoji") return <Marked><span aria-hidden className={styles.emoji}>{icon.value}</span></Marked>;
  if (icon.kind === "image") return <Picture picture={icon.assetId} />;
  const Drawing = drawingOf(icon.name);
  return Drawing === undefined ? <Folder /> : <Marked><Drawing /></Marked>;
}

/** As Roam draws it: open in an open row, which only the row's own button says. */
const Folder = () => (
  <>
    <FolderIcon className={styles.closed} />
    <FolderOpenIcon className={styles.open} />
  </>
);

/** An icon that doesn't show by itself, as a folder does, whether its row is open. Part of the row's button, not another. */
const Marked = ({ children }: { readonly children: ReactNode }) => (
  <>
    {children}
    <span aria-hidden className={styles.cue}><KeyboardArrowDownIcon /></span>
  </>
);

/** The folder until the picture is here. */
function Picture({ picture }: { readonly picture: string }) {
  const hold = useHeld(ProjectIcons, {}, NOTHING);
  const held = hold.kind === "ready" ? hold.held : undefined;
  const action = useAction(held);
  const [read, setRead] = useState<{ readonly picture: string; readonly src: string }>();
  const src = pictures.get(picture) ?? (read?.picture === picture ? read.src : undefined);
  const ask = held?.plain.picture;
  // biome-ignore lint/correctness/useExhaustiveDependencies: asked once for each picture, and again when a link came back
  useEffect(() => {
    if (src !== undefined || ask === undefined) return;
    let current = true;
    void action.overlap((ctx) => ask({ picture }, ctx)).then((result) => {
      if (result.kind !== "done") return;
      const url = `data:image/png;base64,${btoa(Array.from(result.value, (byte) => String.fromCharCode(byte)).join(""))}`;
      if (pictures.size >= KEPT) pictures.clear();
      pictures.set(picture, url);
      if (current) setRead({ picture, src: url });
    });
    return () => {
      current = false;
    };
  }, [picture, src, ask]);
  return src === undefined ? <Folder /> : <Marked><img alt="" className={styles.picture} draggable={false} src={src} /></Marked>;
}
