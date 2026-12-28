# Schedules

Runs a prompt in a Pi Roam project at the times you choose, such as every weekday at 8:00. Each run is a new chat there. A list and a calendar show what came of each.

Pictures: [the calendar](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-schedule/pictures/calendar.png), [a schedule](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-schedule/pictures/schedule.png).

## What you need

- Pi Roam 1.10 or newer, running, with a model provider signed in.
- A project for the runs to work in.
- To see your schedules on an iPhone or iPad as well: the Oppi app and the plugin [`oppi-roam`](https://www.npmjs.com/package/oppi-roam).

## Install

```sh
pi-roam plugin install npm:oppi-schedule
```

If it answers "npm isn't available to this Pi", your Pi Roam was installed without npm. Take the download instead: [its commands](https://github.com/duh17/oppi/blob/main/docs/pi-roam.md#when-pi-roam-has-no-npm).

**First step:** open Pi Roam in your browser, press **Schedules** in the sidebar, then **New schedule**. Give it a name, a project, a prompt and a time.

**It works when** you press **Run now** on the schedule's page and its history shows the run, first as Working and then as Done.

This Pi must be on and awake at that time. A run missed while it was off or asleep still starts up to 12 hours late, unless you choose otherwise in the schedule.

## Settings

There is no settings file. Each schedule has its own: its times, its model or its agent, how late a missed run may start, and how long a run may take.

## Remove

```sh
pi-roam plugin remove npm:oppi-schedule
```

Nothing runs from then on. Your schedules and their history stay in Pi Roam's data, and the chats of past runs stay in their projects. Install the plugin again and the schedules are back and active: to keep one quiet, pause or archive it before you remove the plugin.

## Run as a saved agent

With the plugin Agents ([`oppi-agents`](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-agents/README.md)) beside this one, a schedule's form has the row **Agent**: None, or one of the agents you may start in that project. Each run is then a session of that agent, with its role text, model, thinking level and tools as they are saved at that time, started in your name. The agent brings its own model, so the schedule has none.

- **You choose the agent and the AI provider it runs on.** The schedule keeps that provider. If the agent, or a provider nearer to the project, later leads somewhere else, its runs don't start until you open the schedule and save it again. Another model of the same provider runs. A save on the phone allows nothing: it leaves the agent and its provider as you chose them.
- **It runs as the agent or not at all.** When the agent is gone, isn't offered, can't start or may not work in that project, or when Agents is off, the run fails, no session stays behind, the history says why, and you are asked as about any failed run. The schedule's page says so beforehand.
- A run that comes due while Pi Roam starts waits up to 30 seconds for Agents. So does one started while Agents is switched off and on.
- What was changed while a run waited for Agents counts: the schedule's words, its agent, its person, and that it was moved.
- When Agents is switched off in the middle of a start, that session, "Starting (…)", is put away once Agents is on again. One that a stop of Pi Roam left ready is put away when its run comes to nothing. Only if Agents stays off then, an empty "Picker: …" may stay for you to archive.
- A run ends when its own agent and that one's subagents rest. A session it started by name goes on by itself, has no limit from the schedule, and isn't stopped with it.
- Sessions and subagents that the agent itself starts run on those agents' own providers. The rule about the schedule's provider doesn't cover them; whom it may start is on the agent's page.
- An agent may propose a schedule that runs as one of your agents. The question then says **Runs as** with its name, model and provider.

Without Agents, nothing of this shows and every schedule runs as before.

## The calendar

**Schedules** shows a list or a calendar, by week, day or month, and opens on what you used last. On a narrow window or a phone a week is a row of days to choose from, with that day's runs below it.

- A run stands at its time, as long as it worked, with what came of it. What failed, waits for you or is at work has a colour of its own; what is to come is only an outline. Paused and archived schedules show what they ran. One that went on past midnight is on both days, and one that waits for you is on every day until you answer, in each view, with since when where there is room; after that it is as long as it worked, without the wait, and its card says both.
- Runs of less than about 45 minutes stand under each other, so each name has the whole width. In a crowd a box can stand up to about 50 minutes off its time, so also lower than a longer run beside it that was due later; the card has the exact time, and among themselves the short ones are always in order. What still has no room is a number to press, never one that failed while one that didn't is shown. Runs that last longer have the others beside them.
- A week and a day open with now in the middle. The day's name shows whether something on it failed or waits for you, and a small line says when that is above or below what you see. Press it to go there.
- A schedule that runs every six hours or more often has one line above the hours, with how many runs each day has. It is red only while its latest run that finished failed. Once one goes well again, the day only says how many failed. One that waits for you stands among the hours all the same. Press a day to see each run, those that need you first, then the newest. The history keeps a schedule's newest 200 runs, so one that runs every few minutes has no long past here, and the day the history begins on has no count.
- A month names what needs you, what is at work and what doesn't run every day. The rest is one line, such as "14 routine", with the worst that came of it. Press it to see the day's runs.
- Press a run for its last words, its session, **Run again** and its schedule. A run that waits for you shows its question, and **Answer** opens its session. Press an empty time to come for a new schedule at that quarter hour, in a month for 9:00 that day.
- Keys: in a week or a day, Tab stops once at the days and the schedules that run often, and once in the hours. The arrows go through the runs, and to an hour where none began. In a month they move by day and week, and Tab goes through the day they are on. Page Up and Page Down turn the week, day or month, T goes to today, Enter opens, Escape closes. T and the Page keys are commands, so you can change them.

Times are in your browser's time zone. On the days the clocks change, a run stands at the time a clock on the wall showed.

## What happens to old runs

The sessions of a schedule's newest five runs stay open; older ones are archived, and one with nothing to report already when the next run has ended, but never one that you wrote in, that still works or waits for you, whose agent waits for the answer to a proposal, or whose failure you were asked about and haven't answered. An answer to an agent's question doesn't count as writing. The history keeps each run with its last words, and **Restore** there and on the calendar brings its session back for good, also one you archived yourself, if you may restore sessions in that project.

## When a run takes too long

At its limit (2 hours unless you change it) a run is stopped, marked failed, and you are asked about it. If its session doesn't answer, it is tried for ten more minutes, and then the run counts as failed all the same, so the schedule goes on. What that session does if it ever answers again is up to you: open it and stop it there.

You may write in a run's session. In the middle of its work your message is a part of that work, and the limit stays. Once an agent has answered, your next message begins work of your own there, which has no limit and isn't stopped. A message of yours that still waits for the agent when the limit comes is taken back with the stop: Pi Roam on the Mac puts it into your message box again, the phone doesn't show it. It counts as written, so that session stays open.

## When an agent wants a schedule

Agents can read the schedules they see, and propose: a new one, or another name, other times, another prompt or a saved agent for one there is. A proposal does nothing. It becomes a question in your Inbox, on the Mac and on the phone, for everyone who may edit schedules in that project. On the phone it also stands in the chat of the agent that asked:

- First what is asked, in our words with the schedule's name in quotes, and below it, always the same, what a yes means. Then, each under its label, when it runs, the next runs, the project, the saved agent if it runs as one, the model and the session that asks. For a change, first what is different, as it is now and as it would be, and then what stays the same. When the schedule goes by another time zone than this Pi's, its times name that place, and the next runs are in this Pi's own time, marked "this Pi's time". Where all of them are at the same hour, only the first says it. A zone that names no place, such as Etc/GMT+5, is refused. A long name stands there again, whole. An agent can choose the names of the schedule and the session, so don't go by what they say.
- Last, everything each run would be told; for a change, after what it is told now. Each line of it that isn't empty begins with `│`; a long line that wraps has no mark on its further rows. Everything from there to the end is the agent's, also if it reads like a part of the question.

The Oppi app shows the same as a page: a row for each of these, and what each run would be told in a card of its own, as plain text. Of a long one you see the first lines and how many there are, and a tap shows them all; of a changed one you see it from the first line that changes, and a row says how many do. The buttons stand below it.

**Yes** makes exactly what you read, and its runs act for you from then on. **No** ends it, and holds for a week: for that schedule, or for a new one of that name in that project, whatever the words and whichever session asks. **No, and nothing more from this session** ends that session's proposals for good. The agent is told what you decided.

At most three proposals of one session wait for you, and at most five for one project.

If the schedule was changed, renamed, paused or resumed while the question waited, your yes isn't used and you are asked again, beside what it is now. A one-time schedule whose time has passed isn't made, and you are told.

What can't be shown whole is refused before it reaches you: a prompt too long for one question (about 3,500 characters, fewer when it names an agent, and for a change the old prompt counts too), a name over 80 characters, characters that are invisible or cover others, more than two spaces in a row inside a line.

**Is it really this question?** On the Mac, Pi Roam names who asks: these come from "Plugin", an agent's own from "…'s agent". The phone's Inbox shows these as "Schedules" with a calendar, and an agent's own with its session's name and a speech bubble. An alert shows only the name, so there a question from a session called "Schedules" looks like one of these. Either way it is only a question: no answer to it makes or changes a schedule.

## When a run fails

You get a question in your Inbox, "The schedule “Broken links” failed.", and below it why, and when the run was due. A name too long for the question stands whole at the end. Choose **Run again** or **Leave it**. When a run was skipped because this Pi was off or asleep for too long, it says "was skipped" instead. The question waits until the schedule's next time, or a week at most, and then shows as "Expired" in the Inbox's history: that run says how things are now. A plugin can't take a question back earlier. So after a run by hand went well, or once you archived the schedule, the question may still stand there. Answering it then starts nothing, and you are told why.

On the phone the question comes from "Schedules", is marked as failed, and has **Run again** as its main button. This needs the Oppi plugin.

You aren't asked about a run you stopped, one whose session you put away, or one skipped because the run before still worked.

## From the phone

In a run's chat, the Oppi app shows the schedule's name above what it was told, with "Schedules" below. It is the name the schedule has now, so after a rename old chats show the new one. You see "Schedules" alone if you may not see the schedule, once it is deleted, and in the chats of runs beyond the 200 kept. Pi Roam's own page always says "Schedules", and so does what the agent reads.

A tap on an old run in the Oppi app brings its archived session back for good, as **Restore** does on the Mac, and opens it. The app offers that only if you may restore sessions in that project.

An agent is chosen on the computer, where you see which AI provider it runs on. The app names the agent of a schedule. A save there leaves it as it was decided, also after "No saved Agent"; another agent, or a model beside one, is refused, and nothing is saved.

The app gives up on an answer that takes long, though the schedule may have been made. So asking again for the same schedule within five minutes answers with the one you have, unless it was changed, paused, renamed, moved or removed since. A change you ask for twice is made once.

**Run Now**, and **Run again** in the question about a failed run, go only to an AI provider, at an address, that you allowed in the app ([the limits](https://github.com/duh17/oppi/blob/main/docs/privacy.md#ai-sharing-consent)). If the schedule's model, its agent's, or else the project's, would send anywhere else at that moment, nothing is started, and the app asks you first. The run then uses exactly the model that was checked, also if the schedule or the project gets another one meanwhile, or Pi Roam restarts. This needs a current app and the Oppi plugin of the same version or newer. Runs at their own times ask nobody.

**Restore and Activate** brings an archived schedule back switched on, as Resume does: in your name, from its next time on. Times that passed meanwhile are not made up for.

## When a schedule is moved

It pauses, whoever moved it, because another project means other files, tools and models. Its page says so and names the project, also if it was paused already. Resume it there to let it run in that project, in your name. On the phone the first Resume tells you where it is now, and the next one, from two seconds later, resumes it.

Moving a whole project is different: its schedules stay active, and their next run gets the instructions, skills and defaults of the project's new place.

## Moving from Oppi

`scripts/from-oppi.ts` brings your schedules over from an Oppi server, one at a time, each with your yes. It needs [Bun](https://bun.sh), npm, and the `oppi` command of your server. It only reads from Oppi and changes nothing there. The plugin itself never talks to Oppi. Get the script in a folder of its own, not the installed plugin's:

```sh
npm pack oppi-schedule && tar -xzf oppi-schedule-*.tgz && cd package && npm install
bun scripts/from-oppi.ts show --dir <data folder>
bun scripts/from-oppi.ts make <schedule> --project <project> --dir <data folder>
bun scripts/from-oppi.ts switch <schedule> --dir <data folder>
```

`--dir` is the data folder of the Pi Roam to bring them to, which has to be running; `pi-roam paths` says where it is. There is no default, so nothing goes to the wrong one. The tool signs in there as you, the Pi's owner, and out again.

1. **`show`** lists each schedule as it would become here: project, times and the next three, agent, model, and what doesn't fit. It makes nothing.
2. **`make`** shows one schedule with its whole prompt, asks, and makes it, paused. Asked again, it finds the one it made. It names characters and gaps that hide something from you. With `--private` it only goes into a project that is Private in Pi Roam, itself or by a place above it, only with the model Oppi runs it on, not at all where neither the schedule nor its agent names one in Oppi, and with something hidden only once you type "anyway".
3. Turn the schedule off in Oppi: `oppi schedule pause <schedule>`. Pause it, don't archive it: Restore in Oppi turns an archived schedule on again at once.
4. **`switch`** looks in Oppi whether it is off. Until then Resume is refused, on the Mac and on the phone, so it can't run in both, and agents can't propose changes to it. After it, press Resume.

Run now works before that too, to try it here once. After the switch nothing watches Oppi any more: turned on there again, the schedule runs twice.

A schedule that a saved agent runs in Oppi keeps it when Agents has one of the same name that you may start in the project; `show` and `make` name it, and where its model is another than in Oppi, or may be, as Oppi names none. Otherwise what the agent is told has to be in the project or the prompt.

What doesn't come over: a worktree, an existing session as the target (each run starts a new one), a model the project doesn't offer (`show` and `make` name the one that would run instead, and its provider), and the hours an interval has counted so far. `show` says so for each.

## What this doesn't protect from

- **An agent with a shell on this Mac.** It can do what you can do there: read Pi Roam's data, use your sign-in, change this plugin. That holds for all of Pi Roam. So does an agent you let install or change plugins.
- **What a run reads.** You approve the words, not the files, instructions, skills, model defaults or web pages they lead to. An agent that may edit those changes what a run does without changing the schedule.
- **A saved agent.** Whoever made it can give it another role text, other tools or another model of the same provider. The next run has them, and you aren't asked. Only another provider needs your yes, and only for the agent itself, not for those it starts.
- **An agent with Admin on a project.** Give Admin only to an agent you trust as you trust a person. It can make an invite link for that project and, if it can send web requests, use the link itself. To Pi Roam it is then a person, who can say yes to its own proposals and change your schedules. It can also remove schedules, move or archive the project, and take people's roles away.
- **An agent with Editor on a project** can rename a schedule. Its runs are never told the name.
