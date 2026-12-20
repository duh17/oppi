# MCP servers

Oppi sessions use the MCP servers Pi is configured with, and the app manages them from the phone.

## Where servers come from

- **Global servers:** Pi's `~/.pi/agent/mcp.json`. They load in every host workspace.
- **Workspace servers:** the workspace's `.pi/mcp.json`, once the project is [trusted](#project-trust).
- **Credentials:** Pi's `~/.pi/agent/mcp-auth.json`. Oppi keeps no second store.

A sandbox workspace loads only the global servers you pick for it ([MCP servers in a sandbox](sandbox.md#mcp-servers-in-a-sandbox)). An [Agent](agents.md#tools) gets only the servers it names.

A stdio server runs as a host process with your authority. Configure only servers you trust.

The built-in server `phone` is your iPhone or iPad itself: with [Phone tools](phone-tools.md) on, This iPhone sessions and durable sessions in a host workspace can read and add calendar events there from code mode scripts, and you approve each call on the device. It is not in `mcp.json`, and an Agent gets it only when it lists `phone`. On iPhone and iPad, the **Phone** row at the top of the MCP Servers screen, on every host, turns it on and off.

This iPhone can also use servers you add on the device: see [This iPhone](#this-iphone).

## The MCP Servers screen

- **MCP Servers** in the sidebar lists the global servers, under the **Phone** row on iPhone and iPad ([Phone tools](phone-tools.md#turn-them-on)). The host switcher in its bar chooses the host, as on Providers and Models; This iPhone is one of the hosts (see [This iPhone](#this-iphone)).
- **Workspace Settings → MCP Servers** lists the workspace's servers and, read-only under **From Global**, the global servers that also load there.

The list shows each server's status from a live probe; pull to refresh for a new one. **Connected** means the server accepted its stored credentials.

**+** adds a URL or command server. Use `${NAME}` references for headers, environment variables, and client secrets: literal values are redacted when read back. Select a server to see its tools and errors, enable or disable it, sign in or out, or **Remove Server**. Changes apply to new sessions and after `/reload`.

### Exposure

Each server's **exposure** decides how its tools reach the model:

| Exposure | Effect |
|---|---|
| **Code Mode** (default) | The model writes scripts for the `codemode` tool, which find and call the server's tools. The tools are not declared to the model. |
| **Deferred** | `tool_search` loads matching tools into the model's context. |
| **Direct** | Tools are always declared to the model. |
| **Hidden** | Tools cannot be called. |

Tools are named `mcp__<server>__<tool>`. Every call, including one from a codemode script, goes through the normal tool pipeline, so permission extensions apply.

In a [durable session](sessions.md#tools-and-code-mode) that has `codemode`, every server's tools are reached from codemode scripts whatever their exposure, and the session has no `tool_search`, even when Pi Tools turns it on: a script finds tools with `api()`. **Direct** and **Deferred** apply to classic sessions and to durable sessions without `codemode`; **Hidden** applies everywhere.

In a durable session, a tool that declares an `outputSchema` gives a codemode script its `structuredContent` as an object, not its text. A failed call whose `structuredContent` is `{ error: { code, message } }` resolves to that object so the script can check `result.error?.code`; any other failure rejects with its text. A successful result with no `structuredContent`, or one that does not match the schema, fails the script's call.

`codemode` and `tool_search` are off unless a server's exposure needs one. To keep one on in every session, turn it on under **Agents → Pi → Tools → Optional Pi Tools**. To stop a built-in from loading, add `"extensions": ["-builtin:mcp"]` (or `-builtin:codemode`, `-builtin:tool-search`) to Pi's settings.

## Sign in

Select a server and choose **Sign In**. For OAuth, choose **Open Sign-In Page** and approve. If the browser then fails to load the loopback callback, copy the full `http://127.0.0.1:<port>/callback?...` URL and paste it into Oppi. You can leave the screen and return through **Continue Sign-In**.

**Sign In Again** removes the stored credentials before it starts a new sign-in. You can also run `pi mcp login <server>` on the host.

If a server needs sign-in when a session calls it, that call fails with the reason and the session goes on.

## Questions from MCP servers

A server can ask you for input in the middle of a tool call, such as which folder to use (MCP elicitation). This is off for every server until you turn on **Ask Questions** for it:

| Setting | The server may |
|---|---|
| **Never** (default) | Not ask |
| **On a Card** | Ask for typed answers on an Ask card |
| **On a Card or Link** | Also ask you to open a page in your browser |

From the host: `oppi mcp set <server> --elicitation off|form|form-and-links` (add `--workspace <id>` for a workspace's server). Only durable sessions pass questions on.

- The card names the server. **Send** gives the server your answers; **Ignore** declines.
- A question waits as long as the server's tool timeout: 60 seconds unless its `mcp.json` entry sets `timeout`.
- **A page to open:** the card shows the host on its own and the whole address, and warns when the host could pass for another site. Nothing is fetched until you tap **Open in Browser**, and the page opens in a browser Oppi cannot read. Oppi opens only `https` addresses, or `http` on localhost.
- Your answers go to the server as you gave them. A server must not ask for passwords or keys on a card, and Oppi cannot stop one that does, so allow only servers you trust.

## This iPhone

**MCP Servers** in the sidebar of This iPhone (**This iPad** on iPad) always shows the **Phone** row; on a server's MCP Servers you can pick This iPhone in the host switcher.

This iPhone can also use MCP servers you add on the device, over Streamable HTTP, whenever **Settings → Experiments → Run Agents on This iPhone** is on. Its MCP Servers lists your servers under the **Phone** row, with **Add Server** in the bar; the **MCP Servers** row under the switch switches to This iPhone and opens it. Servers you add here are kept on the device, not in a workspace, and only This iPhone's sessions use them; a paired server's `mcp.json` is separate.

- **Add Server** takes a name and the server's URL: `https`, or `http` to this device or a Tailscale address. Scripts call its tools as `mcp__<name>__<tool>`, from code mode only, in sessions opened after you add it. **Advanced** holds a token and a pre-registered client's **Client ID** and **Client Secret**; most servers need none of them.
- Before it adds the server, the app asks once whether This iPhone may send tool calls to the server's origin, since a tool's arguments can include your files and conversation. **Settings → Privacy & Security → AI Services** lists the answer. Withdraw it and sessions stop using that server, including sessions already open; the server's page then shows **Not Allowed**, and **Allow…** asks again.
- The list and each server's page show its status, which the app checks with the server when the page opens: **Ready**, **Needs Sign-In**, **Token Refused**, **Server Error** with the HTTP code the server answered (such as 404 for a wrong path), **Can't Reach**, **Not Allowed**, or **Off**. The app sends nothing to a server that is **Not Allowed** or **Off**.
- **Sign In**, offered when the server needs it, opens the server's sign-in page in Apple's sign-in browser. The server returns to the app on this device (`http://127.0.0.1:<port>/callback`), and the app registers itself with the server's authorization server, or uses the client ID and secret you entered when adding the server. Once signed in, the page offers **Sign In Again** and **Sign Out**. Sign-in needs `https` or `http` to this device, so a server reached over `http` at a Tailscale address needs a token.
- For a server whose sign-in the app can't do, such as GitHub's, use a token: under **Advanced** when you add it, or **Use a Token…** on its page, offered whenever the server has no token and no **Sign In** to offer, even while it is **Off** or **Can't Reach**. The app sends it as `Authorization: Bearer`. With a token, the page offers **Replace Token…** and **Remove Token**.
- Tokens stay in this device's Keychain. The app reads them at each request, adds them only to requests for the server's URL (its origin, at its path or below), renews an expired sign-in once, and never gives them to the session's scripts or the model. **Sign Out**, **Remove Token** and **Remove Server** delete them, and sessions already open stop sending them.
- Every call is checked when it is made: This iPhone must still be on, and the server still added, on and allowed. A tool the server marks read-only then runs without asking. Every other call shows a sheet with the session, the server, the tool, and its arguments: **Allow Once**, **Always Allow** (that tool on that server), or **Deny**. Unanswered after 2 minutes, or once Oppi leaves the screen, the call is denied. The server's page lists each **Always Allow**; swipe to remove one.
- **Use in Sessions** turns a server off without removing it; calls from sessions already open are refused from then on. A server that does not connect and list its tools within 10 seconds shows as unavailable in that session's code mode list, and the session goes on.
- **Remove Server** deletes its sign-in, token, client secret and **Always Allow** choices, and withdraws the permission for its origin unless another server you added uses it.

## Project trust

Before a host session loads a project's protected resources, Oppi resolves trust the way Pi does: a `project_trust` extension handler, then Pi's saved decision in `~/.pi/agent/trust.json`, then Pi's `defaultProjectTrust` setting.

Trust protects `.pi/settings.json`, `.pi/mcp.json`, `.pi/extensions`, `.pi/skills`, `.pi/prompts`, `.pi/themes`, `.pi/SYSTEM.md`, `.pi/APPEND_SYSTEM.md`, and `.agents/skills`. `AGENTS.md` still loads. Trust controls what loads, not tool permissions or file access.

- When Pi would ask, the phone shows **Trust (remember)**, **Trust this session**, or **Don't trust (remember)**. Remembered choices are saved in Pi's store, shared with the terminal. No answer within 15 seconds allows that session without remembering a decision.
- Only a session you open from the phone can ask. A scheduled start, a resume, or `oppi session create` uses a remembered decision, or allows without remembering when there is none.
- An Oppi-managed worktree inherits the saved trust decision of its workspace's main checkout (trusted or untrusted), so it does not ask again once the main checkout has a decision.
- When a session starts untrusted and skips protected project resources, the session shows a warning listing what was not loaded.
- **Workspace Settings → Project Trust** shows the current answer. To change a remembered **Don't trust**, use Pi on the host.
- Sign-in and live status for a workspace server need a remembered **Trust**. Without one the server shows **Needs remembered trust**.
