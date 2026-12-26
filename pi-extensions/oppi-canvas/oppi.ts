// The two registries of the Oppi plugin (`oppi-roam`) this one contributes to, declared again as its README says ("Offer
// something in a chat", "Add to a thing's page in the app"). Without that plugin nobody reads them.

import { type Ctx, plugin, type ThingId, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { ComponentType } from "react";

const oppi = plugin("oppi.mobile");

type ChatOffer = { readonly id: string; readonly title: string; readonly symbol: string; readonly kind: string; readonly open: (session: string, ctx: Ctx) => Promise<{ readonly thing: string }> };
export const ChatOffers = oppi.registry<readonly ChatOffer[], unknown>("chat-offers", { version: 1 });

export type PagePartProps = {
  readonly workspace: WorkspaceId;
  readonly thing: ThingId;
  readonly pencilOnly: boolean | undefined;
  readonly onPencil: (heard: (gesture: "doubleTap" | "squeeze" | "twoFingerTap") => void) => () => void;
  readonly run: (command: string) => boolean;
};
type PagePart = { readonly kind: string; readonly component?: ComponentType<PagePartProps>; readonly style?: string; readonly shown?: readonly string[] };
export const PageParts = oppi.registry<readonly PagePart[], unknown>("page-parts", { version: 1 });
