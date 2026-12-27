# MCP servers

> **With an Oppi server.** Pi Roam has MCP servers of its own, which you set up there. [Their views](#views-in-the-chat) can show in the app.

Oppi sessions use the MCP servers Pi is configured with, and the app manages them from the phone.

## Where servers come from

- **Global servers:** Pi's `~/.pi/agent/mcp.json`. They load in every host workspace.
- **Workspace servers:** the workspace's `.pi/mcp.json`, once the project is [trusted](#project-trust).
- **Credentials:** Pi's `~/.pi/agent/mcp-auth.json`. Oppi keeps no second store.

A sandbox workspace loads only the global servers you pick for it ([MCP servers in a sandbox](sandbox.md#mcp-servers-in-a-sandbox)). An [Agent](agents.md#tools) gets only the servers it names.

A stdio server runs as a host process with your authority. Configure only servers you trust.

The built-in server `phone` is your iPhone or iPad itself: with [Phone tools](phone-tools.md) on, durable sessions in a host workspace can read and add calendar events there from code mode scripts, and you approve each call on the device. It is not in `mcp.json`, and an Agent gets it only when it lists `phone`. On iPhone and iPad, the **Phone** row at the top of the MCP Servers screen, on every server, turns it on and off.

## The MCP Servers screen

- **MCP Servers** in the sidebar lists the global servers, under the **Phone** row on iPhone and iPad ([Phone tools](phone-tools.md#turn-them-on)). The switcher in its bar chooses the server, as on Providers and Models.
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

## Project trust

Before a host session loads a project's protected resources, Oppi resolves trust the way Pi does: a `project_trust` extension handler, then Pi's saved decision in `~/.pi/agent/trust.json`, then Pi's `defaultProjectTrust` setting.

Trust protects `.pi/settings.json`, `.pi/mcp.json`, `.pi/extensions`, `.pi/skills`, `.pi/prompts`, `.pi/themes`, `.pi/SYSTEM.md`, `.pi/APPEND_SYSTEM.md`, and `.agents/skills`. `AGENTS.md` still loads. Trust controls what loads, not tool permissions or file access.

- When Pi would ask, the phone shows **Trust (remember)**, **Trust this session**, or **Don't trust (remember)**. Remembered choices are saved in Pi's store, shared with the terminal. No answer within 15 seconds allows that session without remembering a decision.
- Only a session you open from the phone can ask. A scheduled start, a resume, or `oppi session create` uses a remembered decision, or allows without remembering when there is none.
- An Oppi-managed worktree inherits the saved trust decision of its workspace's main checkout (trusted or untrusted), so it does not ask again once the main checkout has a decision.
- When a session starts untrusted and skips protected project resources, the session shows a warning listing what was not loaded.
- **Workspace Settings → Project Trust** shows the current answer. To change a remembered **Don't trust**, use Pi on the host.
- Sign-in and live status for a workspace server need a remembered **Trust**. Without one the server shows **Needs remembered trust**, and the global servers listed with it are checked outside the project folder, so one that needs that folder shows as failed there.
- **Global servers in a project you do not trust** still load, but a command server starts in a folder of Oppi's own (`mcp-cwd` in its data directory) instead of the project's. This applies after **Don't trust**, and where Pi's `defaultProjectTrust` is `never`. A server that works on the folder it starts in then finds none of the project's files or fails to start; the session says which failed. To give it the project, trust the project, or set an absolute `cwd` for the server in `mcp.json`. In a trusted project, and in one you have not decided on, it starts in the project folder.

## Views in the chat

A server's tool can come with a view of its own, such as a map ([MCP Apps](https://github.com/modelcontextprotocol/ext-apps)). On a paired Pi Roam where they are turned on (its settings, **Oppi › Extras**), such a call has its view right under it in the chat, also when a codemode script made the call: you can use it there, or open it full screen. An Oppi server doesn't offer them yet.

- **It asks first.** Before anything of a server's runs, the app names the server, its address and every website the view may send to. A yes holds for that server and those websites together, on this device; a view that wants others, or some of two answers mixed, asks again. **Settings → Privacy & Security → Views in Chats** lists what you allowed and withdraws it.
- **What a view gets:** what the agent asked that tool and its answer, your language, time zone and the app's look. It may ask its own server for more by itself, by what the server says only reads.
- **What it can't:** reach any website it didn't name, or your network; read the chat; see other views; send a message. It can offer words, which land in the message field for you to send, and open a link, which shows the whole address first. Both need your tap.
- A view that stops answering is ended and starts again only when you ask.
