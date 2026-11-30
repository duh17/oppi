import {
  definePlugin,
  defineView,
  oppiHost,
  sidebar,
  ViewError,
  type McpAuthFlowSnapshot,
  type McpElicitation,
  type McpExposure,
  type OppiMcpHost,
  type ViewAction,
  type ViewAt,
} from "oppi/v1";
import {
  addPage,
  addRequest,
  listPage,
  MCP_SCREEN_ID,
  mcpScopeOf,
  serverPage,
  signInPage,
  type McpProbe,
} from "./pages.js";

/**
 * MCP Servers as a sidebar view: a scope's list (the global servers in the sidebar, a host
 * workspace's own from its Workspace Settings), each server's detail, the Add form, and the host's
 * OAuth sign-in, drawn by the app's generic list screen. Each page is a projection of
 * `oppiHost().mcp()`: the last known status as it opens, Pi's live probe after that and after each
 * change, and followed once a second while a sign-in is live. It contributes no extension:
 * sessions get their MCP tools from the server's MCP management, not from this plugin.
 */

/** How often a page re-reads a live sign-in. */
const POLL_MS = 1000;

const message = (error: unknown): string =>
  error instanceof Error ? error.message : String(error);

function mcp(): OppiMcpHost {
  const host = oppiHost().mcp();
  if (!host) throw new Error("MCP management is not available on this server.");
  return host;
}

const readFlow = (id: string): McpAuthFlowSnapshot | undefined => {
  try {
    return mcp().auth.get(id);
  } catch {
    return undefined;
  }
};

/** A probe for the list, a server and the Add form; the sign-in it shows for the sign-in page. */
type McpState =
  | { readonly kind: "probe"; readonly probe: McpProbe }
  | { readonly kind: "signin"; readonly flowId?: string; readonly flow?: McpAuthFlowSnapshot };

/** The server a detail page is for; the list and the forms act on none. */
const serverOf = (at: ViewAt): string =>
  at.page.startsWith("server/") ? at.page.slice("server/".length) : "";

/** An action that changes `at`'s server, with what the tapped row sent. */
function change(
  title: string,
  apply: (scope: string, server: string, value: string | boolean | undefined) => Promise<unknown>,
): ViewAction<McpState> {
  return {
    title,
    run: async ({ row, values }, { at }) => {
      await apply(mcpScopeOf(at.target), serverOf(at), row === undefined ? undefined : values[row]);
    },
  };
}

function login(title: string, again: boolean): ViewAction<McpState> {
  return {
    title,
    run: async (_input, { at }) => {
      await mcp().login(mcpScopeOf(at.target), serverOf(at), "phone_browser", { again });
      return { nav: { kind: "present", page: "signin" } };
    },
  };
}

export const mcpView = defineView<McpState>({
  id: MCP_SCREEN_ID,
  title: "MCP Servers",
  icon: "network",
  placement: sidebar({ order: 50, workspace: true, feature: "mcp" }),
  load: async ({ page, target }, previous) => {
    if (page === "signin") {
      // The sign-in this page opened on, kept while it lasts.
      const flowId =
        (previous?.kind === "signin" ? previous.flowId : undefined) ?? mcp().auth.active()?.flowId;
      return { kind: "signin", ...(flowId ? { flowId, flow: readFlow(flowId) } : {}) };
    }
    if (page !== "list" && page !== "add" && !page.startsWith("server/")) return undefined;
    // As a page opens, the last known status at once (`checking`), not Pi's live probe, which the
    // cached read starts and the page's watch then waits for. A failed probe keeps the rows.
    const cached = previous === undefined;
    try {
      const response = await mcp().list(mcpScopeOf(target), { cached });
      return { kind: "probe", probe: { response, checking: cached } };
    } catch (error) {
      const last = previous?.kind === "probe" ? previous.probe : {};
      return { kind: "probe", probe: { ...last, error: message(error), checking: false } };
    }
  },
  page: (state, { page }) => {
    if (state.kind === "signin") return signInPage(state.flow);
    if (page === "list") return listPage(state.probe);
    if (page === "add") return addPage(state.probe);
    const server = serverPage(state.probe, page.slice("server/".length));
    return "gone" in server ? undefined : server;
  },
  watch: ({ page }, changed) => {
    // The Add form needs only the scope's name and trust, which the first read has.
    if (page === "add") return () => undefined;
    // The live probe, joined where the first read started it.
    changed();
    // A sign-in changes on the host without a tap here: follow it while it is live, and probe again
    // once it ends, since it changed the server's state.
    let flowSeen = false;
    const timer = setInterval(() => {
      const active = oppiHost().mcp()?.auth.active();
      if (!active && !flowSeen) return;
      flowSeen = active !== undefined;
      changed();
    }, POLL_MS);
    return () => clearInterval(timer);
  },
  actions: {
    enabled: change("Enabled", (scope, server, value) =>
      mcp().patch(scope, server, { enabled: value === true }),
    ),
    exposure: change("Exposure", (scope, server, value) =>
      mcp().patch(scope, server, { exposure: value as McpExposure }),
    ),
    // Off, form, or form-and-links; the host's patch refuses anything else.
    elicitation: change("Ask Questions", (scope, server, value) =>
      mcp().patch(scope, server, { elicitation: value as McpElicitation }),
    ),
    logout: change("Sign Out", (scope, server) => mcp().logout(scope, server)),
    remove: {
      title: "Remove Server",
      run: async (_input, { at }) => {
        await mcp().remove(mcpScopeOf(at.target), serverOf(at));
        return { nav: { kind: "pop" } };
      },
    },
    login: login("Sign In", false),
    "login.again": login("Sign In Again", true),
    "signin.continue": {
      title: "Continue Sign-In",
      run: () => ({ nav: { kind: "present", page: "signin" } }),
    },
    "signin.cancel": {
      title: "Cancel Sign-In",
      run: () => {
        const active = mcp().auth.active();
        if (active) mcp().auth.cancel(active.flowId);
      },
    },
    callback: {
      title: "Submit",
      run: async ({ values }, { state }) => {
        const flow =
          (state.kind === "signin" ? state.flowId : undefined) ?? mcp().auth.active()?.flowId;
        const input = values.callback;
        if (!flow || typeof input !== "string" || !input.trim())
          throw new ViewError("Paste the full callback URL.");
        await mcp().auth.submit(flow, input);
      },
    },
    add: {
      title: "Add",
      run: async ({ values }, { at }) => {
        let request: ReturnType<typeof addRequest>;
        try {
          request = addRequest(values);
        } catch (error) {
          throw new ViewError(message(error));
        }
        await mcp().add(mcpScopeOf(at.target), request);
        return { nav: { kind: "pop" } };
      },
    },
  },
});

export default definePlugin({ views: [mcpView] });
