import {
  definePlugin,
  defineView,
  oppiHost,
  sidebar,
  ViewError,
  type OppiSkillsHost,
} from "oppi/v1";
import { filesPage, listPage, skillPage, SKILLS_SCREEN_ID, type SkillsRead } from "./pages.js";

/**
 * Skills as a sidebar view: the server's catalog, each Skill's page with its server default, and
 * its files as folder pages, drawn by the app's generic list screen. A file row opens the app's
 * own file viewer, which edits a Skill's file as the server allows. Each page is a projection of
 * `oppiHost().skills()`: read when the page opens, and again after a change any page of the view
 * made (the host draws every open page again after an action).
 */

const message = (error: unknown): string =>
  error instanceof Error ? error.message : String(error);

function skills(): OppiSkillsHost {
  const host = oppiHost().skills();
  if (!host) throw new Error("Skills are not available on this server.");
  return host;
}

type Catalog = Awaited<ReturnType<OppiSkillsHost["listSkills"]>>;
type Detail = Awaited<ReturnType<OppiSkillsHost["getSkillDetail"]>>;

/** `list`, `skill/<id>`, `files/<id>`, `files/<id>/<folder>` (the folder URI-encoded as one segment). */
type Target =
  | { readonly kind: "list" }
  | { readonly kind: "skill" | "files"; readonly id: string; readonly folder: string };

function parse(page: string): Target | undefined {
  const [kind, id = "", folder] = page.split("/");
  if (page === "list") return { kind: "list" };
  if (kind === "skill" && id && folder === undefined) return { kind: "skill", id, folder: "" };
  if (kind === "files" && id) {
    try {
      return { kind: "files", id, folder: folder === undefined ? "" : decodeURIComponent(folder) };
    } catch {
      return undefined;
    }
  }
  return undefined;
}

/** What a page is drawn from: the catalog for the list, one Skill's detail for its own pages. */
type SkillsState =
  | { readonly kind: "list"; readonly catalog: SkillsRead<Catalog> }
  | (Extract<Target, { kind: "skill" | "files" }> & { readonly detail: SkillsRead<Detail> });

export const skillsView = defineView<SkillsState>({
  id: SKILLS_SCREEN_ID,
  title: "Skills",
  icon: "sparkles.rectangle.stack",
  placement: sidebar({ order: 30, feature: "skills" }),
  load: async ({ page }) => {
    const target = parse(page);
    if (!target) return undefined;
    if (target.kind === "list") {
      try {
        return { kind: "list", catalog: { value: await skills().listSkills() } };
      } catch (error) {
        return { kind: "list", catalog: { error: message(error) } };
      }
    }
    try {
      return { ...target, detail: { value: await skills().getSkillDetail(target.id) } };
    } catch (error) {
      // A Skill that is no longer in the catalog closes its pages.
      if (error instanceof Error && /not found/i.test(error.message)) return undefined;
      return { ...target, detail: { error: message(error) } };
    }
  },
  page: (state) => {
    if (state.kind === "list") return listPage(state.catalog);
    if (state.kind === "skill") return skillPage(state.detail, state.id);
    const files = filesPage(state.detail, state.id, state.folder);
    return "gone" in files ? undefined : files;
  },
  actions: {
    enabled: {
      title: "Enabled",
      run: async ({ row, values }, { state }) => {
        const value = row === undefined ? undefined : values[row];
        if (state.kind !== "skill" || typeof value !== "boolean")
          throw new ViewError("This page has no switch.");
        await skills().setSkillEnabled(state.id, value);
      },
    },
  },
});

export default definePlugin({ views: [skillsView] });
