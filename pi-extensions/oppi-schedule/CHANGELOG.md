# Changelog

## [0.61.0]

The first release on npm.

- Run a prompt in a project once, every so often, on days of the week or by a cron expression. Each run is a new chat.
- See your schedules as a list, or as a calendar by day, week or month, with what came of each run.
- When a run fails you are asked whether to run it again.
- Agents can propose a schedule or a change to one. Nothing changes before your yes.
- With the plugin Agents (`oppi-agents`), a schedule can run as one of your saved agents, with its role, model, thinking level and tools. A run starts only on the AI provider the agent had when you chose it. Agents can propose one by its name, and `from-oppi.ts` keeps the one a schedule has in Oppi.
- With the plugin `oppi-roam`, your schedules are in the Oppi app too, and a failed run asks there whether to run it again. **Run Now** and **Run again** go only to an AI provider you allowed on that phone: else the app asks first.
- If you ran this plugin before its release: your stored schedules and proposals change, and the plugin from before can't read them any more. Copy Pi Roam's data folder first if you may want to go back.
