// A project's icon, in the shape of Oppi's `IconChoice` (`server/src/shared/types/icon.ts`), and what the page asks of it. Data
// only: the page and the server load it.

import { arr, bool, bytes, lit, method, nul, obj, Server, type Static, str, union, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";

const EmojiIcon = obj({ kind: lit("emoji"), value: str({ min: 1, max: 64 }) });
/** An SF Symbol by its name. The app draws Apple's, the page a drawing of ours (`drawings.tsx`) or the folder. */
const SymbolIcon = obj({ kind: lit("symbol"), name: str({ max: 128, pattern: "^[A-Za-z0-9.-]+$" }) });
/** Named by its content: another picture is another id. */
export const PictureId = str({ pattern: "^ia_[A-Za-z0-9_-]{43}$" });
const PictureIcon = obj({ kind: lit("image"), assetId: PictureId });

export const Icon = union([EmojiIcon, SymbolIcon, PictureIcon]);
export type Icon = Static<typeof Icon>;
/** What needs no picture sent along; null: the folder. */
export const PlainIcon = union([EmojiIcon, SymbolIcon, nul()]);
export type PlainIcon = Static<typeof PlainIcon>;

/** The largest picture taken, as it comes. */
export const PICTURE_MAX = 2 * 1024 * 1024;
/** The longest side of a picture as it is kept, in pixels. */
export const PICTURE_SIDE = 128;

/** A project the reader is let in to. `edit`: they may choose its icon. */
export const IconRow = obj({ project: WorkspaceId, icon: union([Icon, nul()]), edit: bool() });
export type IconRow = Static<typeof IconRow>;

/** The icons as one person sees them: only of projects they are let in to. */
export const ProjectIcons = oppiMobile.remote("project-icons", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  state: {
    /** False while icons are turned off (`pairing/extras.ts`). */
    on: bool(),
    /** Null until they are known, and while icons are turned off: Roam draws its own rows then. */
    projects: union([arr(IconRow), nul()]),
  },
  methods: {
    choose: method(obj({ project: WorkspaceId, icon: PlainIcon })),
    choosePicture: method(obj({ project: WorkspaceId, picture: bytes({ min: 1, max: PICTURE_MAX }) }), PictureId),
    /** The PNG of a picture a project here has. */
    picture: method(obj({ picture: PictureId }), bytes()),
  },
});
