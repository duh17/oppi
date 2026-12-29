# background-jobs

Built-in Oppi plugin (durable sessions, with a **Jobs** chat view) and classic Pi extension (`index.ts`) that moves long shell commands to the background and reports results as follow-ups. Off by default (`oppi extensions enable background-jobs`).

Bash waits 15 seconds. If the command is still running, it becomes a background job and a composer pill shows it. In the terminal the band stays collapsed: a spinner, the job, and the last output line. Ctrl+O, the same key as tool output, expands the tail and wraps long lines; click the band to toggle that too. In Oppi, tap a job row in the pill's drawer to see that job's live output tail, colors and progress redraws included. The tail refreshes with the widget (at most every 400 ms) and is display only; the model still gets output once, in the batched result. Finished results are batched at the next safe model boundary, or sent once when the session is idle. A stop does not wake the model just to acknowledge them. A trailing `&` backgrounds immediately. Polling a running job is blocked.

In an Oppi auto-stop session (subagents auto-stop by default), when the agent finishes its reply while jobs are still running, the session stays busy until a result arrives. The result continues the run without polling or model requests during the wait, so a supervising parent hears the final answer instead of "waiting on the build". Oppi keeps a session with running jobs loaded through the pending wake either way. Stop interrupts the wait; queued steering and follow-up messages typed by the user can also continue the run. Custom follow-ups from other extensions cannot end the wait because Pi does not report them to extensions, so the turn does not hold while another extension reports a pending wake on `oppi:pending-wake:v1`, such as `subagents` with a supervised child still due.

Other Oppi sessions do not hold the turn. The agent settles while jobs run, results start a new turn when they arrive, and other extensions' follow-ups start a turn right away. The first time a turn would end with a job running, the extension runs `oppi session get <id> --json` once and remembers `launch.autoStop` for the rest of the session. It never polls. If the lookup fails (plain Pi, no `oppi` CLI, or a session Oppi does not know), it holds, as before.

In an auto-stop session, a server or watcher that never exits keeps the session busy. Cancel the job or stop the session when you no longer need it. This extension does not provide a detached-job mode.

## Try it

Link the package where Pi discovers extensions, or run:

```bash
pi -e ./server/plugins/background-jobs
```

Then ask for a command that should keep running, or call the `background_job` tool with `start`.

## Server-Durable implementation

`server.ts`, the plugin for durable sessions, uses conversation-owned background tasks and the reporter pattern
from pi-durable's `test/examples/23-subagent-background.ts`. A stable request ID
makes follow-up admission replay-safe; the Harness handles the queue. A Stop
keeps a report already queued. Oppi's next message joins it: one turn sees the
report and then the message, so the agent never spends a turn on the report
before it reads what you asked. A second report still queued waits for the turn
after. A job that
finishes while its session is stopped starts the session again and wakes the
model. A `bash` command waiting in the foreground parks its call on a signal
from the runner instead of watching the job list. Interrupted shell commands
are reported, never rerun.

The model receives the complete bounded result, while Oppi displays a compact
result card instead of a synthetic user bubble containing raw output. This uses
generic input presentation metadata shared by live and history projections.

The job pill in a durable session is a chat view (`view.ts`), drawn from the saved job list
whenever someone looks, so it is back after a restart with nothing to restore. It shows while a
backgrounded job runs or a finished one is not cleared. Its words count the running jobs
("2 running", or "3 finished" once none runs), and add "· 1 failed" while a job failed or was
interrupted after the person last opened the view; the summary's danger tone then turns the pill's
icon red. The pill counts how long the oldest running
job has run.

A job is one row: its whole shell command, never a row per process. **Running** lists each
background job, and each `bash` call still in the foreground, by a short title (the program and
its first plain arguments, without a leading `cd … &&`, options, pipes, or redirects). Its status
line says `Running`, the folder, and, while the page is on screen, the CPU, memory and listening
ports of the job's processes together; a timeout reads "kills in 4m". **Stop** asks first, then
sends SIGTERM to every process of the job. The detail holds the last 8 lines of output (480
characters at most, escape codes removed, a carriage-return progress line at its latest state),
a row for each listening port, and **Full output**, which opens the job's `proc://` view as a
tab of the chat. A port bound beyond loopback
opens as **Open host:PORT** at the host paired devices reach this server at
(`oppiHost().deviceHost()`, the host its pairing invite names), never the device's own localhost;
one bound only to `127.0.0.1` or `::1` reads "localhost only", and one with no such host to name
shows without Open. **Finished**,
folded, lists how each job ended and ran (`exit 1 · 2m 14s`) and its last lines, which the
runner records with the job when it ends, and **Clear Finished**.

The processes are the ones the job's command runs as (`oppiHost().execPids`) and every process
under them in the host's process table (`processes.ts`): `ps` for the tree, `lsof` (or Linux's
`ss`) for its ports, and no ports when neither answers. They are sampled every 2 seconds while
the page is on screen, never for the pill and never for any other process. Stop reads the tree
again as it acts: a job whose sampled process is no longer under it, or whose pid now names a
process started at another time, is refused and nothing is signalled. A job ended by Stop reports
itself cancelled to the agent, as `background_job__cancel` does. A sandbox job's processes run in
its VM: it shows no usage or ports, and its Stop cancels it as `background_job__cancel` does.

In durable sessions the job tools are `background_job__start` and `background_job__cancel`, in the
`background_job` namespace; a request that offers `codemode` leaves them to its scripts.

The live output is read from what the job's runner already holds in memory. It is never saved,
and it does not reach the transcript or the model. A job's output is still saved once, when the
job ends, and the model reads it once, in the result.

`proc://<id>` opens the job's own page as a tab of the chat: beside it on an iPad, over it on an
iPhone. It
shows the status with the time and Stop, the folder, start and end times,
the command, and all the output the runner keeps, following new lines while the job runs. The app
reads it through the server's internal-URL routes only while the view is on screen. After
delivery the view reads the result card's output. Each job records when it ended (`endedAt`) and
how many characters of output it dropped (`dropped`), so a long job's output keeps its place
after it ends. After a server restart, a job still listed as running shows blank output until it
is marked interrupted: its live output lived only in the old process.

The classic extension above is unchanged. It can publish only Pi's widget, which
has no buttons, so it offers no Stop. See
[Durable background jobs](../../../dev/architecture-server/durable-extension-ui.md#background-jobs)
for restart, output, and Stop details.
