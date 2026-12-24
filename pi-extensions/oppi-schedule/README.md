# Schedules

Runs a prompt in a Pi Roam project at the times you choose. Each run is a new session there.

In development: the list, a schedule's page and form, runs, agents' proposals and questions about failed runs work, also through a restart or a crash.

## What happens to old runs

The sessions of a schedule's newest five runs stay open; older ones are archived, and one with nothing to report already when the next run has ended, but never one that you wrote in, that still works or waits for you, whose agent waits for the answer to a proposal, or whose failure you were asked about and haven't answered. An answer to an agent's question doesn't count as writing. The history keeps each run with its last words, and **Restore** there brings its session back for good, if you may restore sessions in that project.

## When a run takes too long

At its limit (2 hours unless you change it) a run is stopped, marked failed, and you are asked about it. If its session doesn't answer, it is tried for ten more minutes, and then the run counts as failed all the same, so the schedule goes on. What that session does if it ever answers again is up to you: open it and stop it there.

You may write in a run's session. In the middle of its work your message is a part of that work, and the limit stays. Once an agent has answered, your next message begins work of your own there, which has no limit and isn't stopped. A message of yours that still waits for the agent when the limit comes is taken back with the stop: Pi Roam on the Mac puts it into your message box again, the phone doesn't show it. It counts as written, so that session stays open.

## When an agent wants a schedule

Agents can read the schedules they see, and propose: a new one, or another name, other times or another prompt for one there is. A proposal does nothing. It becomes a question in your Inbox, on the Mac and on the phone, for everyone who may edit schedules in that project:

- First what is asked, in our words with the schedule's name in quotes, and below it, always the same, what a yes means. Then, each under its label, when it runs, the next runs, the project, the model and the session that asks. For a change, first what is different, as it is now and as it would be, and then what stays the same. When the schedule goes by another time zone than this Pi's, its times name that place, and the next runs are in this Pi's own time, marked "this Pi's time". A zone that names no place, such as Etc/GMT+5, is refused. A long name stands there again, whole. An agent can choose the names of the schedule and the session, so don't go by what they say.
- Last, everything each run would be told; for a change, after what it is told now. Each line of it begins with `│`; a long line that wraps has no mark on its further rows. Everything from there to the end is the agent's, also if it reads like a part of the question.

**Yes** makes exactly what you read, and its runs act for you from then on. **No** ends it, and holds for a week: for that schedule, or for a new one of that name in that project, whatever the words and whichever session asks. **No, and nothing more from this session** ends that session's proposals for good. The agent is told what you decided.

At most three proposals of one session wait for you, and at most five for one project.

If the schedule was changed, renamed, paused or resumed while the question waited, your yes isn't used and you are asked again, beside what it is now. A one-time schedule whose time has passed isn't made, and you are told.

What can't be shown whole is refused before it reaches you: a prompt too long for one question (about 3,500 characters, and for a change the old prompt counts too), a name over 80 characters, characters that are invisible or cover others, more than two spaces in a row inside a line.

**Is it really this question?** On the Mac, Pi Roam names who asks: these come from "Plugin", an agent's own from "…'s agent". The phone shows only the name, so there a question from a session called "Plugin" looks like one of these. Either way it is only a question: no answer to it makes or changes a schedule.

## When a run fails

You get a question in your Inbox, "The schedule “Broken links” failed.", and below it why, and when the run was due. A name too long for the question stands whole at the end. Choose **Run again** or **Leave it**. When a run was skipped because this Pi was off or asleep for too long, it says "was skipped" instead. The question waits until the schedule's next time, or a week at most, and then shows as "Expired" in the Inbox's history: that run says how things are now. A plugin can't take a question back earlier. So after a run by hand went well, or once you archived the schedule, the question may still stand there. Answering it then starts nothing, and you are told why.

You aren't asked about a run you stopped, one whose session you put away, or one skipped because the run before still worked.

## From the phone

The app gives up on an answer that takes long, though the schedule may have been made. So asking again for the same schedule within five minutes answers with the one you have, unless it was changed, paused, renamed, moved or removed since. A change you ask for twice is made once.

**Restore and Activate** brings an archived schedule back switched on, as Resume does: in your name, from its next time on. Times that passed meanwhile are not made up for.

## When a schedule is moved

It pauses, whoever moved it, because another project means other files, tools and models. Its page says so and names the project, also if it was paused already. Resume it there to let it run in that project, in your name. On the phone the first Resume tells you where it is now, and the next one, from two seconds later, resumes it.

Moving a whole project is different: its schedules stay active, and their next run gets the instructions, skills and defaults of the project's new place.

## Moving from Oppi

`scripts/from-oppi.ts` brings your schedules over from an Oppi server, one at a time, each with your yes. It needs [Bun](https://bun.sh), this folder's `npm install`, and the `oppi` command of your server. It only reads from Oppi and changes nothing there. The plugin itself never talks to Oppi.

```sh
bun scripts/from-oppi.ts show --dir <data folder>
bun scripts/from-oppi.ts make <schedule> --project <project> --dir <data folder>
bun scripts/from-oppi.ts switch <schedule> --dir <data folder>
```

`--dir` is the data folder of the Pi Roam to bring them to, which has to be running; `pi-roam paths` says where it is. There is no default, so nothing goes to the wrong one. The tool signs in there as you, the Pi's owner, and out again.

1. **`show`** lists each schedule as it would become here: project, times and the next three, model, and what doesn't fit. It makes nothing.
2. **`make`** shows one schedule with its whole prompt, asks, and makes it, paused. Asked again, it finds the one it made. It names characters and gaps that hide something from you. With `--private` it only goes into a project that is Private in Pi Roam, itself or by a place above it, only with the schedule's own model, and with something hidden only once you type "anyway".
3. Turn the schedule off in Oppi: `oppi schedule pause <schedule>`. Pause it, don't archive it: Restore in Oppi turns an archived schedule on again at once.
4. **`switch`** looks in Oppi whether it is off. Until then Resume is refused, on the Mac and on the phone, so it can't run in both, and agents can't propose changes to it. After it, press Resume.

Run now works before that too, to try it here once. After the switch nothing watches Oppi any more: turned on there again, the schedule runs twice.

What doesn't come over: saved agents (a project is the agent), a worktree, an existing session as the target (each run starts a new one), a model the project doesn't offer (`show` and `make` name the one that would run instead, and its provider), and the hours an interval has counted so far. `show` says so for each.

## What this doesn't protect from

- **An agent with a shell on this Mac.** It can do what you can do there: read Pi Roam's data, use your sign-in, change this plugin. That holds for all of Pi Roam. So does an agent you let install or change plugins.
- **What a run reads.** You approve the words, not the files, instructions, skills, model defaults or web pages they lead to. An agent that may edit those changes what a run does without changing the schedule.
- **An agent with Admin on a project.** Give Admin only to an agent you trust as you trust a person. It can make an invite link for that project and, if it can send web requests, use the link itself. To Pi Roam it is then a person, who can say yes to its own proposals and change your schedules. It can also remove schedules, move or archive the project, and take people's roles away.
- **An agent with Editor on a project** can rename a schedule. Its runs are never told the name.
