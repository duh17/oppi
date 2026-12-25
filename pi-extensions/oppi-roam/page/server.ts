// What a thing's page in the app (`web.tsx`) asks of Roam's server: the app's own link to a chat, a project or a thing. It
// names this Pi, which the page can't know.

import { allow, constant, deny, type FacetHost, type FacetSelf, forbidden, type PiRoamPrincipal, TargetNames, until, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { PageHeadScripts } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { messages } from "../phone/messages.ts";
import { PhoneSide } from "../phone/phones.ts";
import { HEAD_SCRIPT, PageLinks } from "./contract.ts";

export function pageLinks(host: FacetHost<PiRoamPrincipal>, facet: FacetSelf): void {
  facet.contribute(PageHeadScripts, { source: HEAD_SCRIPT, when: "always" });
  host.serve(
    PageLinks,
    (_params, _principal, _admitted, self) => {
      const side = self.registry(PhoneSide);
      const server = () => {
        const known = side.value?.server();
        if (known === undefined) throw forbidden("oppi.mobile: this Pi's identity can't be read now");
        return known;
      };
      // Each reads as the caller, so Roam decides what they may see.
      return {
        place: async ({ workspace }, ctx) => {
          const { kind } = await until((await ctx.get(Workspace, { workspace })).info, () => true, ctx);
          const id = encodeURIComponent(workspace);
          return kind === SessionWorkspace.name ? `oppi://session/${id}?server=${server()}` : `oppi://sessions?workspace=${id}&server=${server()}`;
        },
        thing: async ({ thing, from }, ctx) => {
          const [row] = (await until((await ctx.get(TargetNames, { workspaces: "", things: thing, at: "" as WorkspaceId })).things, () => true, ctx)).rows;
          if (row === undefined) throw forbidden("oppi.mobile: no such thing for them", { message: messages.message("pageGone") });
          return row.workspace === from ? null : `oppi://thing/${encodeURIComponent(thing)}?server=${server()}`;
        },
      };
    },
    { admit: (_params, principal) => constant(principal.kind === "person" ? allow({}) : deny("oppi.mobile: people only")) },
  );
}
