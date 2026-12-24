// Where a project's icon is chosen: one emoji, a drawing, a picture or none. Each choice counts at once and closes it.
// A modal route: opened from a row's menu on a phone it takes the place of that menu's sheet, and Back closes it.

import { Button, IconButton, Input } from "@earendil-works/elanor-react";
import type { WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ErrorLine, FolderIcon, ImageIcon, NotAvailable, type RouteShape, SheetFrame, useAction, useHeld, useMessages, useWorkspace } from "@earendil-works/pi-roam/v1/web";
import type { ModalRouteProps } from "@earendil-works/pi-roam/v1/web/kit";
import { useId, useRef, useState } from "react";
import { messages } from "../phone/messages.ts";
import { type Icon, PICTURE_MAX, PICTURE_SIDE, type PlainIcon, ProjectIcons } from "./contract.ts";
import { DRAWINGS } from "./drawings.tsx";
import styles from "./icons.module.css";
import type { IconsHeld } from "./project-icon.tsx";

/** The last whole character of `text`: typing another emoji over the one before chooses that. */
const lastOf = (text: string) => [...new Intl.Segmenter(undefined, { granularity: "grapheme" }).segment(text.trim())].at(-1)?.segment ?? "";

/**
 * `file` small and square, from its middle: a photo needs no long way to the Pi. What this browser can't read goes as it
 * is, for the Pi to say so. The Pi draws it anew in any case.
 */
async function squared(file: File): Promise<Uint8Array> {
  const picture = await createImageBitmap(file).catch(() => undefined);
  if (picture === undefined) return new Uint8Array(await file.arrayBuffer());
  const side = Math.min(picture.width, picture.height);
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = PICTURE_SIDE;
  const pen = canvas.getContext("2d")!;
  pen.imageSmoothingQuality = "high";
  pen.drawImage(picture, (picture.width - side) / 2, (picture.height - side) / 2, side, side, 0, 0, PICTURE_SIDE, PICTURE_SIDE);
  picture.close();
  const drawn = await new Promise<Blob | null>((resolve) => canvas.toBlob(resolve, "image/png"));
  return new Uint8Array(await (drawn ?? file).arrayBuffer());
}

const INFO = ["info"] as const;
const READ = ["on", "projects"] as const;
export const pickerRoute: RouteShape<string> = { parse: ([value = "", ...inner]) => ({ value, inner }), format: (project) => [project] };

export function IconPicker({ route, close }: ModalRouteProps<string>) {
  const { t } = useMessages(messages);
  const project = route.value as WorkspaceId;
  const hold = useHeld(ProjectIcons, {}, READ);
  const place = useWorkspace(project, INFO);
  const inside = () => {
    if (hold.kind === "loading") return null;
    if (hold.kind !== "ready") return <NotAvailable />;
    const { on, projects } = hold.held.data;
    if (!on) return <p className={styles.off} role="status">{t("iconOff")}</p>;
    if (projects === null) return null;
    const row = projects.find((each) => each.project === project);
    return row?.edit === true ? <Choices close={close} held={hold.held} icon={row.icon} project={project} /> : <NotAvailable />;
  };
  return <SheetFrame onClose={close} title={t("iconTitle", place.kind === "ready" ? place.held.data.info.name : "")}>{inside()}</SheetFrame>;
}

type ChoicesProps = { readonly close: () => void; readonly held: IconsHeld; readonly icon: Icon | null; readonly project: WorkspaceId };
function Choices({ close, held, icon, project }: ChoicesProps) {
  const { t } = useMessages(messages);
  const action = useAction(held);
  const file = useRef<HTMLInputElement>(null);
  const [typed, setTyped] = useState<string>();
  const [wrong, setWrong] = useState<string>();
  const hint = useId();
  const off = action.pending;
  const choose = async (chosen: PlainIcon) => {
    setWrong(undefined);
    const result = await action.run((ctx) => held.plain.choose({ project, icon: chosen }, ctx));
    if (result.kind === "done") close();
  };
  const choosePicture = async (picture: File) => {
    setWrong(undefined);
    const bytes = await squared(picture);
    if (bytes.byteLength > PICTURE_MAX) return setWrong(t("iconBigPicture"));
    const result = await action.run((ctx) => held.plain.choosePicture({ project, picture: bytes }, ctx));
    if (result.kind === "done") close();
  };
  return (
    <div className={styles.picker}>
      <label className={styles.group}>
        <span className={styles.label}>{t("iconEmoji")}</span>
        <Input
          aria-describedby={hint}
          autoComplete="off"
          className={styles.field}
          data-oppi-icon-emoji=""
          onChange={(event) => {
            const emoji = lastOf(event.currentTarget.value);
            setTyped(emoji);
            // Letters on the way to one, as some keyboards' emoji search has them, are not refused.
            if (/\p{Emoji_Presentation}|\p{Regional_Indicator}{2}|\ufe0f/u.test(emoji)) void choose({ kind: "emoji", value: emoji });
          }}
          onKeyDown={(event) => {
            if (event.key === "Enter" && typed) void choose({ kind: "emoji", value: typed });
          }}
          onFocus={(event) => event.currentTarget.select()}
          value={typed ?? (icon?.kind === "emoji" ? icon.value : "")}
        />
        <span className={styles.hint} id={hint}>{t("iconEmojiHint")}</span>
      </label>
      <fieldset className={styles.group}>
        <legend className={styles.label}>{t("iconDrawings")}</legend>
        <div className={styles.choices}>
          {Object.entries(DRAWINGS).map(([symbol, { Drawing, title }]) => (
            <IconButton
              aria-label={t(title)}
              aria-pressed={icon?.kind === "symbol" && icon.name === symbol}
              data-oppi-icon-symbol={symbol}
              density="default"
              disabled={off}
              hierarchy="secondary"
              key={symbol}
              onClick={() => void choose({ kind: "symbol", name: symbol })}
              title={t(title)}
            >
              <Drawing />
            </IconButton>
          ))}
        </div>
      </fieldset>
      <div className={styles.choices}>
        <Button data-oppi-icon-picture="" disabled={off} hierarchy="secondary" iconStart={<ImageIcon />} onClick={() => file.current?.click()}>
          {t("iconChoose")}
        </Button>
        <Button aria-pressed={icon === null} data-oppi-icon-none="" disabled={off} hierarchy="secondary" iconStart={<FolderIcon />} onClick={() => void choose(null)}>
          {t("iconNone")}
        </Button>
      </div>
      <input
        accept="image/png,image/jpeg,image/webp,image/gif"
        className={styles.file}
        onChange={(event) => {
          const [picture] = event.currentTarget.files ?? [];
          event.currentTarget.value = "";
          if (picture !== undefined) void choosePicture(picture);
        }}
        ref={file}
        tabIndex={-1}
        type="file"
      />
      <ErrorLine text={wrong ?? action.error} />
    </div>
  );
}
