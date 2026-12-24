# Oppi server architecture: Session runtime

Direction: the runtimes on this page belong to the Oppi server alone. In Pi Roam:

| Subject | Whose it is there |
| --- | --- |
| Running sessions, models, subagents | Pi Roam's own |
| Schedules | `oppi-schedule` |
| Agents' roles and icons | a plugin of their own |
| Their frames for the app | `oppi-roam`, with the shared code |

Part of [Oppi server architecture](../architecture-server.md).

## Runtime ownership

`SessionRuntimes` (`runtime-router.ts`) dispatches by persisted `Session.runtime`: `"oppi"` → `SessionManager`, `"pi-tui"` → `PiTuiMirrorRuntime`.

- A disconnected mirror promotes to `"oppi"` on resume or stream open if `canResumeStoppedMirrorAsOppi` (only Resume if its terminal may run); a bridge takes over an `"oppi"` session only after terminal confirmation and managed stop.
- Crash startup resumes sessions stored as running (never `stopping` or create-only `ready`).

## Managed SDK runtime

`SessionManager` coordinates live sessions via `session-coordinators.ts` (`SessionBroadcaster` owns sequence numbers/catch-up) behind `AgentBackend` (`agent-backend.ts`); `SdkBackend` wraps Pi's `AgentSession`.

- `session-work-root.ts` owns a session's host directory (start/attachments create; reads/cleanup never do).
- `GondolinManager` mounts workspace `.pi/skills` read-only at VM boot (outside VM fingerprint; skips entries a guest could retarget via `ownerResolvedPath`). All VM mounts share `serializedProvider` (Gondolin does not queue host `vm.fs` calls).
- Sandbox sessions load only VM-readable Skills (`loadSandboxSkills`, `durable-project-resources.ts`) and VM context files (`readVmTextFileWithin`, 1 MiB). Classic disables host Skill discovery (`confineSandboxLoader`); classic `/skill:` expands via `GondolinExecutionEnv.readSkillFile` and returns VM refusals as `handled` (never throws, or Pi falls back to host `readFileSync`).
- Classic reads sandbox `.pi` text through `SandboxProjectFiles`.
- Sandbox host-side extensions require opt-in (Agent selection, `sandboxConfig.hostExtensions`, or package `oppi.classicRuntimes` / plugin `runtimes` declaring `"sandbox"` outside the workspace folder; the workspace's own need `hostExtensions`). Durable subagent spawns pass `agentOptsIn: false` in sandboxes. Both engines list opted-in host tools in the prompt; never branch on extension or tool names.

## Server durable

- Classic is the default engine and [fixes-only](../architecture-server.md#engines); durable is opt-in (`experimental.serverDurable === true`).
- `parseRequestedEngine` resolves create `engine` (`defaultSessionEngine` for schedules): Agent `requiredEngine` → requested `engine` → durable if flag on, else classic (classic for a `durableUnsupportedFeature`, or a `piSessionFile` import off durable-only; durable imports copy: `durable-pi-import.ts`). Requesting durable while flag off → 409; unknown engine → 400; durable + unsupported feature → 400 before creating a row; idempotent replay with different engine → 409. `capabilities.sessionEngines.default` reports the active default.
- The `durable-only` profile (`server-profile.ts`, config `profile`) makes durable the only engine. `SessionManager.durableOnly` latches it at construction; every reader takes that flag: `durableSessionsAvailable()` is true whatever the flag says, `SessionStartCoordinator` refuses every non-durable start (`DurableOnlyError`, 409), create and schedule routes refuse classic and Incognito before saving a row, the Mirror bridge upgrade answers 404, `SessionListService` never reads the Pi session catalog, and the extension list (`listedExtensions`) and Agent choices leave out plugin-less Pi extensions. `/server/info` reports `capabilities.sessionEngines.engines: ["durable"]`; nothing is deleted.
- The flag latches at startup and updates live only via `setDurableSessionsAvailable`. Every server constructs `DurableHarness` (plugin screens and extension lists read it, and existing durable sessions keep resuming even when the flag is off). A bound conversation never switches between host and sandbox or changes sandbox workspace.

### Harness and stores

- `DurableHarness` (`durable-harness.ts`) owns the shared `ModelRuntime`, registry, reloads, run-policy settings, and extension lists (wired via one `bind(...)`; layout in `durable-store.ts`, plugin catalog in `durable-plugin-catalog.ts`).
- Each root session tree gets a `SessionHost` store at `$OPPI_DATA_DIR/durable/sessions/<rootSessionId>/` (`meta.json`, `session.sqlite`, proper-lockfile directory lock), idle-closed when unused. `Session.serverDurable.storeId` is the root session id. A state store replaces `session.sqlite` ([State storage](state-storage.md#state-store-seam)).
- Store open fences stopped conversations (`DurableStartupRestore.fenceStopped`) using `Storage.listDurableStoreSessions` (never a server-wide session scan) and aborts their tasks without reading background-jobs docs. Multi-session readers hold the store open with `SessionHost.retain`.
- Startup search catch-up skips stores whose `session.sqlite`/`-wal` mtimes trail `durable_store_synced:<storeId>` by >2 s (state store: unchanged revision) when all sessions have current rows.
- `SessionHost` exposes `controller()` (`DurableAgentController`: request-id dedupe, `oppi.request-content` fingerprint, admission, failure cards), `models()`, and `transcript()`. Every client input passes through the controller (`clientTurnId` becomes `requestId`; prefixes in `durable-request-ids.ts` are reserved).
- `DurableBackend` + `DurableClassicEvents` (`durable-classic-events.ts`) remain the classic-event facade over the conversation view watch (`pi.live`, `pi.inbox`, `onRunState`) for server consumers (Live Voice, telemetry).

### Sandbox execution

Sandbox conversations persist `oppi.execution-runtime` and attach `GondolinExecutionEnv` before scheduling resumes—failing closed if unattached. Shell/search runs under `setsid` and kills the guest process group on cancel/timeout (recorded via pre-exec handshake); cleanup never stops the shared VM.

### Startup, restart, and failure

- After listening, startup restores queued stores in parallel: each reopens, fences non-active conversations with its scheduler paused, attaches its sessions, resumes. Starts and input restore their store first; routes show its sessions `starting`. Unopenable stores are unqueued with a warning; stale-locked ones retry once the lock expires.
- Crashes and graceful restarts continue the original submission without a continuation prompt; unsafe tools cut off by a crash report interruption and never rerun.
- Past its Stop deadline (`DurableBackend.captureEmergencyDisposalForStop`), `RunningToolCalls` (`durable-running-calls.ts`) abandons calls ignoring `AbortSignal` and kills their `NodeExecutionEnv` commands so Stop never hangs on `Conversation.abort`.
- Run failures (`pi.live.runFailure`, excluding Stop/`nothing_to_answer`) and faulted tasks (`Storage.scanTasks`, `oppi.failure-cards` watermark): quota `model_error` tries each fallback once per request (`oppi.model-fallback`, `oppi-switch:`, held settle), else commits once under `oppi-failure:` (`pickModel`).
- `restartLimit: Infinity` keeps parked tasks across restarts (asks, confirms, `spawn`/`SubmissionSettled`, child followers/`oppi.child-changed`). `SessionHost.pendingWakers` excludes blocked tasks.
- Storage errors trigger serialized store reopen retries (`SessionStartCoordinator.reattachDurable`; fatal → `store_failed`). Compromised directory locks never recover—the host seals permanently (`ELOCKED` → `durable_store_locked`) and never empties lock dirs.

### MCP in durable sessions

- `durable-mcp.ts` wraps Pi's MCP loader (`pi-mcp-internals.ts`) behind `oppi.mcp/<sessionId>[/<server>]` and a `LiveCell` cleared on `close()`. Project `.pi/mcp.json` requires `resolveManagedProjectTrust`; MCP tools replay only with `readOnlyHint` or `idempotentHint`. Codemode-only servers cache tool lists per sandbox workspace (`mcp-tool-cache.ts`).
- Sandbox MCP (`sandbox-mcp.ts`) loads only opted-in global servers: HTTP servers check Allowed Hosts; stdio servers run in the workspace VM via `VmStdioTransport`.
- `durable-mcp-elicitation.ts` handles `elicitation/create` (form and `form-and-links` URL mode; URLs validated by `mcp-elicitation.ts`) for servers declaring `oppi.elicitation`: one in-process wait per server, renewing open call timeouts while shown, withdrawn on restart (`durable-mcp-elicitation.test.ts` pins the Pi seam).

### Durable extensions

- `PluginHost` (`plugin-host.ts`, discovery in `plugin-discovery.ts`) loads built-ins, `<agentDir>/plugins/`, and enabled user-scope Pi packages (project trust off) via jiti `virtualModules` (`oppi/v1`, pi-durable, chord, pi-ai, pi-schema) onto a store-less Chord host. `codemodeScriptSandbox` (`codemode-sandbox.ts`) caps scripts at 256 MiB each and 32 live VMs server-wide; more queue. Tools awaiting sessions must park or time out.
- **Direct tools:** beside `codemode`, a durable request offers only `DURABLE_DIRECT_TOOL_NAMES`; `syncDirectTools` keeps `modelTools`. Read `enabledTools`, never `agent.tools`, for what a conversation has.
- Name collisions resolve before Chord: owner plugins may replace non-core built-ins (never core `REQUIRED_PLUGINS`), loaded beats new, and failed reloads keep previous working code.
- `oppiHost()` (`durable-oppi-host.ts`) binds once in a non-writable `globalThis` slot and scopes answers to the caller's server-created `env`.
- Internal `read` URLs (`durable-internal-urls.ts`) are read-only and caller-scoped (no sandbox `ssh://`); `SchemeViewer` registrations expose `GET|POST …/sessions/{id}/internal-url[/stop]` and advertise via `/server/info`.
- Built-in selection roles are pinned by `tests/durable-builtin-selection.test.ts`; reloads replace in place. Disabled built-ins stay installed (excluded from selections); `removed` built-ins and `ownerOff` owner plugins unload; `OFF_BY_DEFAULT_PLUGINS` need `enabled` or Agent `builtIns`; held-back Agent plugins fail (`agent_plugins_unavailable`).
- `oppi.session` (`durable-session-doc.ts`) maps conversation → Session. `auto-name` is an opt-in Pi package (`offerShippedAutoName`), not a built-in. `piDefaultTools` governs Pi tools (global-only in sandboxes).

## Subagents

`oppi.sessions` (`server/plugins/subagents/server.ts`) provides the `subagent` namespace's tools (`subagent__spawn`, `__send`, `__wait`, `__stop`, `__list`) over `oppi.subagents` and Harness ownership edges (`launch.parentSessionId` is the write-once copy for thread lists).

- `spawn` creates the child in one commit; messages deliver via idempotent `oppi.session-reporter` tasks (`Child.reported` prevents duplicates). `wait: true` binds child ownership to the spawning task so Stop propagates; background spawns use a background anchor.
- A reporter reports only once the child is idle with no pending wakers that end on their own (its own reporters, jobs with a timeout or moved from the foreground); a job that may never end does not hold it. One report carries every answer no report, `wait` or `spawn` took, oldest first. A failure reports at once with those answers; a Stop reports nothing.
- `wait` runs in-process until children finish (ignoring a child's own background jobs with a note), atomically taking the same untaken answers and withdrawing the newest report if it has not reached the parent, whose text it returns first. `Child.reported` holds the newest taken answer; a record from an older server without it counts answers only after the message being answered, and `wait` returns just its latest answer. Reserved prefixes (`durable-request-ids.ts`): `oppi-spawn:`, `oppi-report:`, `oppi-send:`.
- **Worktrees:** `DurableThreads.planWorktree` checks host runtime, git repo, and ownership (`"new"` never adopts an existing worktree; missing worktrees fail closed via `ensureManagedWorktreeBinding`).
- **Tools & nesting:** `narrowTools` intersects with the parent's enabled tools; a namespace names its tools, and a script-only tool brings `codemode`. `childDelegationGrant` (`agent-launch-service.ts`) allows root spawns and propagates `allowNestedDelegation` (never in sandboxes); `OPPI_CALLER_SESSION_ID` parents CLI spawns.
- **Agents & lifecycle:** `resolveDurableAgent` (`durable-agent.ts`) snapshots Agent capabilities into `oppi.agent` at launch (skipped classic extensions warn). `DurableThreads` materializes child Sessions once (`durable-thread:<conversationId>`, `autoStop`), activating under session lock (`SessionManager.withIncomingWork`). Parent Stop aborts waking tasks only; children and jobs keep running.

## Durable gaps and branching

- `DurableNotSupportedError` (`server_durable_not_supported`) rejects `abortBash`, `appendAssistantMessage`, classic queued-turn replacement, branch summaries, Incognito, and classic-only extensions.
- Idle tree navigation (`durable-branches.ts`) forks per branch in `oppi.branches` and re-attaches via `switchDurableConversation`. Forks run through `SessionHost.forkConversation` (never Pi JSONL fork); shares export via temp JSONL (`durable-export.ts`).
- After an abort, queued inputs wait for the next message; after a failed run, `DurableAgentController.continueAfterFailedRun` commits `continue` after the failure card.

## Saved Agents and schedules

- `agent-capabilities.ts` is the sole Agent → session capability compiler for both engines. `agent-definitions.ts` owns validation (invalid/unmigrated rows refuse to launch).
- `AgentLaunchService` owns idempotency, target constraints, and launch dispatch (failing closed on incompatible targets; crashes during `launching` never auto-redispatch). Skills identify by canonical path (`listSkills`).
- `AgentScheduleRunner` leases due runs; `at` schedules archive in the same transaction that completes their slot so restores never rerun.

## Terminal mirror runtime

`PiTuiMirrorRuntime` owns `/mirror/v1/bridge` on the shared `AgentRuntimeTransport` interface. Disconnected mirrors stay `"pi-tui"` until explicitly resumed as managed.
