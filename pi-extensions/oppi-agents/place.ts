// Where the page is, in its address: all agents, or one, and the project a person came from or chose. So Back, a reload and
// a link keep both.

import { type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { RouteShape } from "@earendil-works/pi-roam/v1/web";

export type Place = { readonly agent?: string; readonly project?: WorkspaceId };

/** Before a project's id. No agent's id has a colon, so the two are never mixed up. */
const PROJECT = "project:";

export const PLACE: RouteShape<Place> = {
  parse: (segments) => {
    const [agent] = segments[0]?.startsWith(PROJECT) ? [] : segments;
    const [project, ...inner] = agent === undefined ? segments : segments.slice(1);
    if (inner.length > 0 || (project !== undefined && !/^project:[\w-]+$/.test(project))) return undefined;
    return {
      value: { ...(agent === undefined ? {} : { agent }), ...(project === undefined ? {} : { project: project.slice(PROJECT.length) as WorkspaceId }) },
      inner,
    };
  },
  format: ({ agent, project }) => [...(agent === undefined ? [] : [agent]), ...(project === undefined ? [] : [`${PROJECT}${project}`])],
};
