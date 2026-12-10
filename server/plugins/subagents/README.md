# subagents

Built-in Oppi plugin (durable sessions, with a **Subagents** chat view) and classic Pi extension (`index.ts`) that provides the `subagent` tool and live child-session status. Off by default (`oppi extensions enable subagents`, or enabled per Agent via **Subagents**).

`launch` creates a child through `oppi session create` and returns immediately. One async `oppi session wait` watches those ids so the widget can go to Done. With `supervise` left on, settlement, attention, stall, and wait failure start a visible parent turn. A timeout while a child is still running does not. Prompt-cache refresh is Pi's warmer; this extension does not send acknowledgment replies to keep it warm. `supervise: false` is the detached path: widget wait only, no settlement turn. A bash `oppi session create` this session saw is the same widget-only wait. Do not also call `oppi session wait`.

A row uses the general activity-row link, `oppi://session/<id>`. Oppi already opens that, and offers the session's menu on it. This package does not add a screen. A saved-agent emoji from `launch.agentIcon` is prefixed on the title. The activity row has no icon slot, so SF Symbol and genmoji icons are not drawn here. The pill shows only while a child needs you or works: its title is `Subagents`, and its subtitle counts the live children, most urgent first (`1 failed · 1 needs you · 2 working`). Finished children alone do not keep it on screen. The body lists every child in four sections, each left out when empty. **Needs You** lists children that ask a question or failed, oldest first. A failed child stays there until it is messaged or stopped. **Working** lists working children, the oldest run first, so a row does not move while it works. **Recent** lists the three newest finished children. **Earlier** holds every other finished child, newest first, behind one row (`40 finished`) that opens like any disclosure row, so the drawer stays short until you open it. A row's title is the child's name, its second line what changed (no state word: the section says it), and its third line the model.

Each child's row is a disclosure row: tapping it shows the child's newest answer as Markdown (the durable pill below reads answers; this package does not, so its rows show the rest), what it is doing now while it works, and a line with its full model, thinking level, spend, worktree, and run time. Its link moves to a trailing button, and touch and hold still gives the session's menu. Needs You and Recent answers show up to 1,500 characters; a working child's previous answer and an Earlier answer show up to 240. The server drops a native surface over its limits (64 KB, 32 KB of text, 80 blocks, 160 activity rows), so the panel is built under them: every child's row first, in section order, then answers with the room left. A thread too big for that (past about 70 children, one block per row) shows the newest children that fit, and a last row, `N more in Thread`, links to `oppi://thread/<the launching Oppi session id>`, which opens the session list with that thread. This package learns that id from the `launch.parentSessionId` of a child's `oppi session get`; until it has read one, that row has no link. In a terminal the same children are a compact band: a state mark, the name, and status and model when they fit. The raw session URL is not printed there. The model is a snapshot from `oppi session get`, taken when a child is launched or the parent session loads; it does not update continuously while the child works. Working, attention, and Done update through `oppi session wait`. A widget get is not a parent model turn. Neither is the observation timeout.

Durable sessions draw the same children from the built-in `oppi.sessions` extension, this package's plugin (`server.ts`, `widget.ts`, and `view.ts`), which imports the same `subagents.ts` row helpers. A change to those helpers changes both. The durable pill is a chat view (`view.ts`, listed in `definePlugin({ views })`): the pill is its page's summary, and its drawer and its pane draw the same page, so the app names nothing of this plugin. The page knows more about each child: the current step, the question, the error or the answer's first line, the thinking level, the spend, the worktree's commits ahead and whether it is dirty (taken when a run ends), how long a finished or failed run took, and, through the row's `since`, how long a working child's run or an open question has lasted. A finished, failed, or stopped row does not count up.

The durable pill shows whenever the chat has any child — both children spawned by the `subagent` tool and Sessions launched with this chat as their parent (`oppi agent launch`, `oppi session create`, read via `oppiHost().childSessions` and `oppiHost().sessionActivity`, deduplicated by Session id). It says the one most urgent count, in its tone, short enough never to be cut: `4 failed`, else `1 needs you`, else `2 working`, with the oldest working run's time; once nothing is live, it stays quietly as `N done` (`secondary` tone, no status tint or timer). The page's summary subtitle counts every live child, most urgent first (`1 failed · 1 needs you · 2 working`). The page has three sections, each left out when empty: **Needs You**, **Working**, and **Recent**, folded, with every finished child newest first. A section lists at most twelve children; a last row, `N more in Thread`, opens the thread for the rest. A row leads with the icon of the saved Agent the child was spawned as (the item's `icon`; `person` for a child without one, and in an app without icons), its title is the child's name, its subtitle what it is doing (the tool it runs, the latest line it writes, `Waiting on background work`), its status a state word with the model, spend and worktree. A tap opens the child (`oppi://session/<id>`). Its detail is the child's newest answer in Markdown, up to 1,500 characters for Needs You, Working and the three newest finished children and 240 for the rest, then its session id and its worktree branch as selectable lines, which is how you copy them. A page too large for the server's 64 KB budget cuts every answer to a glance, then leaves the answers out; every child keeps its row.

A working child's row and one that asks a question offer **Stop** on a swipe (on a Mac, in its context menu); it asks first and then stops the child's Session as the app's Stop does (`oppiHost().stopSubagent`, which refuses a Session this chat did not launch). A failed child's row offers **Dismiss** the same way, never as a button on the row. Once two children fail, the Needs You section carries **Clear Failed**. A dismissal belongs to the child's Session, which it leaves running or stopped as it was: Dismiss here (`oppiHost().childSessions`), Dismiss on the child's row in the app, and Stop all clear the error the Session rests on. The row leaves Needs You for Recent, keeps its error, and returns to Needs You only when that child's next run fails too. The view reads the children's Sessions whenever someone looks, so it comes back as it was after a server restart. Dismissals an earlier version saved in the plugin's own document are applied to the children's Sessions the first time the page is drawn, then that document is emptied.

The watcher writes a child's state at once, and what a child is doing (a change every streamed word) at most every two seconds and only while the chat's page is on screen: the pill counts states, so nothing streams to the phone for a page nobody has open. A Classic chat has no chat views and keeps this package's widget.

## How it finds them

There is no children-list API. `parentSessionId` is stored on create, and `oppi session list` cannot filter by parent. Scanning that list would read every session.

This package only remembers launches from the current parent: the `subagent` tool, or a bash `oppi session create` it saw. Working, attention, and Done come from `oppi session wait`. It takes a one-time snapshot of the children the pill draws as rows, after a launch or parent reload, to capture names, emoji, model, and context usage; each refresh also looks at a few of the others in turn, so a deleted session leaves the count. It does not run a periodic refresh. A busy get does not clear Needs attention; wait still owns that.

```bash
oppi session get <id> --json
```

That is the public one-session API. A raw HTTP client would also need the owner token and port, which is worse for a copyable extension. A dedicated children route would be cleaner later. It does not exist, and this reference does not add one.

## Try it

Link the package where Pi discovers extensions, or run:

```bash
pi -e ./server/plugins/subagents
```

Then, from a parent session:

```bash
oppi session create --workspace <workspace> --name scout --json --prompt "Reply with one word."
```

Tap the row to open that session. Reload the extension in an already-running session before expecting the widget.
