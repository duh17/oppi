import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import * as c from "../../ansi.js";
import { expandHome } from "../../shared/path-utils.js";
import type { Session } from "../../types.js";
import {
  localApiRequest,
  throwIfAborted,
  type LocalApiConnection,
  type LocalApiRequestOptions,
} from "../local-api-client.js";
import {
  codeValue,
  nonEmptyDetails,
  printDetails,
  printList,
  printTextBlock,
  setCapturedCliExitCode,
  writeHumanLine,
  writeJsonEnvelope,
} from "../output.js";
import { inferWorkspaceIdFromCwdForCli, resolveWorkspaceIdForCli } from "../resources.js";
import { resolveThinkingFromFlags, resolveToolPolicyFromFlags } from "../launch-flags.js";
import { resolveModelFlagForCli } from "../model-resolution.js";
import { createLocalApiCommandContext, handleModelResolvingCliError } from "../command-support.js";
import {
  assertNotSelfTargetingSession,
  callerSessionIdFromEnvironment,
} from "../../session-caller-identity.js";
import { resolveSessionIdTargets } from "../session-id-target.js";
import { parseDurationMs } from "./wait.js";
import {
  clipListCell,
  compactSessionListRow,
  formatSessionListRelativeTime,
  listSessions,
  sessionWorkspaceMeta,
} from "./session-list.js";
import {
  eventText,
  inspectJsonResult,
  inspectSession,
  printTraceOutline,
  type SessionTraceEvent,
} from "./session-inspect.js";
import { attributeManagedSessionMessage } from "../managed-session-message.js";
import {
  assertNoCommandError,
  heldForRestart,
  printSessionNotice,
  resolveSendStreamingKind,
  sendSessionInput,
} from "./session-interactions.js";
import {
  parseWatchCondition,
  runSessionWatch,
  WAIT_DEFAULT_POLL,
  WAIT_DEFAULT_SUMMARY_EVERY,
  WAIT_DEFAULT_TIMEOUT,
  type WaitProgressSnapshot,
} from "./session-watch.js";
import { ProgramStatusEmitter, type ProgramStatusStream } from "../program-status-osc.js";
import { isRecord } from "../../shared/json-shape.js";

type SessionListApiCall = <T>(path: string, options?: LocalApiRequestOptions) => Promise<T>;
type SessionCliOutput = (data: Record<string, unknown>, human: () => void) => void;

export interface SessionCliCallerContext {
  /** Immutable for one in-process command; shell callers continue using the environment fallback. */
  callerSessionId?: string;
  /** Cancels long-running in-process session commands such as wait polling. */
  signal?: AbortSignal;
  /** UI-only wait snapshots. Not printed on the human CLI. */
  onLiveSnapshot?: (text: string) => void;
}

export async function cmdSession(
  storage: LocalApiConnection,
  action: string | undefined,
  positional: string[],
  flags: Record<string, string>,
  cwd = process.cwd(),
  callerContext: SessionCliCallerContext = {},
): Promise<void> {
  const requestedMode = action || "list";
  const mode = requestedMode === "start" ? "create" : requestedMode;
  const jsonOutput = flags.json === "true";

  const callerSessionId = callerContext.callerSessionId ?? callerSessionIdFromEnvironment();
  const { call, output } = createLocalApiCommandContext(storage, jsonOutput, callerContext.signal);

  try {
    flags = normalizeSessionFlagAliases(mode, flags);
    if (mode === "import") {
      if (positional.length > 1) {
        throw new Error("Usage: oppi session import <path-or-local-id> [flags]");
      }
      await importLocalSession(storage, positional[0], flags, call, output, cwd);
      return;
    }
    const rawTargets = sessionTargetsForMode(mode, positional);
    // Exact self-target stays local so managed callers fail before any HTTP call.
    assertNotSelfTargetingSession(rawTargets, callerSessionId);
    if (mode === "wait" && new Set(rawTargets).size !== rawTargets.length) {
      throw new Error("session ids must be unique");
    }
    const resolvedTargets = await resolveSessionIdTargets(rawTargets, call);
    assertNotSelfTargetingSession(resolvedTargets, callerSessionId);

    if (mode === "list") {
      const result = await listSessions(storage, flags, call);
      const sessions = Array.isArray(result.sessions) ? result.sessions : [];
      output({ sessions: sessions.map(compactSessionListRow) }, () => {
        const nowMs =
          typeof result.serverNow === "number" && Number.isFinite(result.serverNow)
            ? result.serverNow
            : Date.now();
        printList(
          `Sessions (${sessions.length})`,
          sessions.map((session) => {
            const path = clipListCell(session.path ?? session.piSessionFile ?? "", 56);
            const activity = session.lastActivity ?? session.lastModified;
            const relativeActivity =
              typeof activity === "number" ? formatSessionListRelativeTime(activity, nowMs) : "";
            return {
              id: session.id ?? "?",
              status: session.status ?? "?",
              title: clipListCell(session.name ?? session.firstMessage ?? "(unnamed)", 88),
              meta: [
                sessionWorkspaceMeta(session),
                `worktree ${session.worktreeId ?? "main"}`,
                relativeActivity,
              ],
              details: path ? [`path ${path}`] : [],
            };
          }),
          { empty: "No sessions found." },
        );
      });
      return;
    }

    if (mode === "get") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const result = await call<Record<string, unknown>>(`/sessions/${encodeURIComponent(id)}`);
      output(result, () => {
        const session = result.session as Partial<Session> | undefined;
        printDetails(
          "Session",
          nonEmptyDetails([
            ["ID", codeValue(session?.id ?? id)],
            ["Status", session?.status ?? "unknown"],
            ["Name", session?.name ?? ""],
            ["Workspace", session?.workspaceName ?? session?.workspaceId ?? ""],
            ["Worktree", session?.worktreeId ?? ""],
            ["Model", session?.model ?? ""],
          ]),
        );
      });
      return;
    }

    if (mode === "create") {
      await createSession(storage, flags, jsonOutput, output, callerSessionId);
      return;
    }

    if (mode === "send") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const text = attributeManagedSessionMessage(
        resolvePromptInput(flags.text, "--text"),
        callerSessionId,
      );
      const commandType = resolveSendStreamingKind(flags) ?? "prompt";
      const result = await sendSessionInput(id, commandType, text, call, flags["turn-id"]);
      assertNoCommandError(result);
      const held = heldForRestart(result);
      output(
        { session_id: id, command: commandType, ...(held ? { held: "server_restart" } : {}) },
        () =>
          printSessionNotice(
            held
              ? `${commandType} held until the server restarts → ${id}`
              : `${commandType} sent → ${id}`,
          ),
      );
      return;
    }

    if (mode === "abort") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const result = await call<Record<string, unknown>>(
        `/sessions/${encodeURIComponent(id)}/command`,
        { method: "POST", body: { type: "abort" } },
      );
      assertNoCommandError(result);
      output({ session_id: id, command: "abort" }, () =>
        printSessionNotice(`aborted turn → ${id}`),
      );
      return;
    }

    if (mode === "wait") {
      const ids = resolvedTargets;
      if (ids.length === 0) throw new Error("session id is required");
      if (new Set(ids).size !== ids.length) throw new Error("session ids must be unique");
      const condition = parseWatchCondition(flags.for, "either");
      if (condition === "any-change") {
        throw new Error("--for must be idle, attention, or either");
      }
      const requireAll = flags.all === "true" && ids.length > 1;
      const progress: WaitProgressSnapshot[] = [];
      const summaryEveryMs = parseDurationMs(flags["summary-every"] ?? WAIT_DEFAULT_SUMMARY_EVERY);
      // Opt-in OSC 7501 reports for the terminal this command runs in. Cleared on every exit.
      const programStatusEmitter =
        flags["program-status"] === "true"
          ? new ProgramStatusEmitter(controllingTerminalStream(jsonOutput), ids)
          : undefined;
      let outcome: Awaited<ReturnType<typeof runSessionWatch>>;
      try {
        outcome = await runSessionWatch(
          ids,
          {
            condition,
            requireAll,
            intervalMs: parseDurationMs(flags.poll ?? WAIT_DEFAULT_POLL),
            timeoutMs: parseDurationMs(flags.timeout ?? WAIT_DEFAULT_TIMEOUT),
            summaryEveryMs,
            onSummary: (snapshot) => {
              if (progress.length < 50) progress.push(snapshot);
              if (!jsonOutput) writeHumanLine(formatWaitProgress(snapshot));
            },
            ...(programStatusEmitter
              ? { onSessionObserved: (session) => programStatusEmitter.update(session) }
              : {}),
            ...(callerContext.onLiveSnapshot
              ? { onLiveSnapshot: callerContext.onLiveSnapshot }
              : {}),
            ...(callerContext.signal ? { signal: callerContext.signal } : {}),
          },
          call,
          () => {},
        );
      } finally {
        programStatusEmitter?.clear();
      }
      throwIfAborted(callerContext.signal);
      const progressJson =
        progress.length > 0 ? { progress: progress.map(progressJsonSnapshot) } : {};
      if (outcome.kind === "timeout") {
        output(
          {
            timed_out: true,
            code: "wait_timeout",
            condition: outcome.condition,
            pending: outcome.pending,
            sessions: outcome.sessions.map((session) => ({
              session_id: session.sessionId,
              status: session.status ?? null,
              ...(session.programStatus ? { program_status: session.programStatus } : {}),
              ...(session.pendingWake ? { pending_wake: true } : {}),
              tools_this_turn: session.toolsThisTurn,
              ...(session.pendingDialogs !== undefined
                ? { pending_dialogs: session.pendingDialogs }
                : {}),
              ...(session.last !== undefined ? { last: session.last } : {}),
            })),
            ...progressJson,
          },
          () => {
            printDetails("Wait timed out — still ongoing", [
              ["Condition", outcome.condition],
              ["Pending", outcome.pending.join(", ")],
            ]);
            printList(
              "Sessions",
              outcome.sessions.map((session) => ({
                id: session.sessionId,
                status: session.status ?? "unknown",
                title: session.name ?? session.sessionId,
              })),
            );
          },
        );
        return;
      }
      if (outcome.kind === "all") {
        output(
          {
            condition: outcome.condition,
            sessions: outcome.sessions.map((session) => ({
              session_id: session.sessionId,
              status: session.status ?? null,
              ...(session.programStatus ? { program_status: session.programStatus } : {}),
              ...(session.pendingWake ? { pending_wake: true } : {}),
              ...(session.pendingDialogs !== undefined
                ? { pending_dialogs: session.pendingDialogs }
                : {}),
            })),
            ...progressJson,
          },
          () => {
            printDetails("✓ Wait condition met", [
              ["Condition", outcome.condition],
              ["Sessions", outcome.sessions.length],
            ]);
            printList(
              "Sessions",
              outcome.sessions.map((session) => ({
                id: session.sessionId,
                status: session.status ?? "unknown",
                title: session.sessionId,
              })),
            );
          },
        );
        return;
      }
      const status = outcome.status ?? null;
      const reason = outcome.reason;
      const pendingDialogs = outcome.pendingDialogs;
      const outputDelta = outcome.outputDelta;
      const outputDeltaKind = outcome.outputDeltaKind;
      output(
        {
          session_id: outcome.sessionId,
          reason,
          status,
          ...(outcome.programStatus ? { program_status: outcome.programStatus } : {}),
          ...(outcome.pendingWake ? { pending_wake: true } : {}),
          ...(pendingDialogs !== undefined ? { pending_dialogs: pendingDialogs } : {}),
          ...(outputDelta !== undefined ? { output_delta: outputDelta } : {}),
          ...(outputDeltaKind !== undefined ? { output_delta_kind: outputDeltaKind } : {}),
          ...progressJson,
        },
        () => {
          const waitDetails: [string, unknown][] = [
            ["Session", codeValue(outcome.sessionId)],
            ["Reason", reason],
            ["Status", status ?? "unknown"],
          ];
          if (pendingDialogs !== undefined) waitDetails.push(["Dialogs", pendingDialogs]);
          printDetails("✓ Wait condition met", waitDetails);
          if (outputDelta) {
            printTextBlock(
              outputDeltaKind === "delta" ? "Output delta" : "Latest output",
              outputDelta,
            );
          }
        },
      );
      return;
    }

    if (mode === "read" || mode === "trace") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const params = new URLSearchParams();
      if (mode === "read" && flags.tail) params.set("tail", flags.tail);
      if (mode === "trace" && flags.include) params.set("include", flags.include);
      const result = await call<Record<string, unknown>>(
        `/sessions/${encodeURIComponent(id)}/trace${querySuffix(params)}`,
      );
      output(withoutSessionMetadata(id, result), () => {
        const trace = Array.isArray(result.trace) ? (result.trace as SessionTraceEvent[]) : [];
        printList(
          `${mode === "read" ? "Messages" : "Trace"} for ${id} (${trace.length})`,
          trace.map((event) => ({
            status: event.type ?? "event",
            title: eventText(event) || "(empty)",
          })),
          { empty: "No trace events returned." },
        );
      });
      return;
    }

    if (mode === "events") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const params = new URLSearchParams();
      if (flags.since) params.set("since", flags.since);
      const result = await call<Record<string, unknown>>(
        `/sessions/${encodeURIComponent(id)}/events${querySuffix(params)}`,
      );
      output(result, () => {
        const events = Array.isArray(result.events)
          ? (result.events as Array<{ seq?: number; type?: string }>)
          : [];
        printList(
          `Events for ${id} (${events.length})`,
          events.map((event) => ({
            id: event.seq ?? "?",
            title: event.type ?? "event",
          })),
          { empty: result.live === false ? "Session is not live." : "No events returned." },
        );
      });
      return;
    }

    if (mode === "stop") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const result = await call<Record<string, unknown>>(
        `/sessions/${encodeURIComponent(id)}/stop`,
        {
          method: "POST",
        },
      );
      const session = result.session as Partial<Session> | undefined;
      output({ session_id: id, status: session?.status ?? "stopped" }, () =>
        printSessionNotice(`stopped ${id}`),
      );
      return;
    }

    if (mode === "dismiss") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const result = await call<{ dismissed?: boolean; session?: Partial<Session> }>(
        `/sessions/${encodeURIComponent(id)}/dismiss`,
        { method: "POST" },
      );
      const dismissed = result.dismissed === true;
      output(
        {
          session_id: id,
          dismissed,
          ...(result.session?.programStatus
            ? { program_status: result.session.programStatus }
            : {}),
        },
        () => printSessionNotice(dismissed ? `dismissed ${id}` : `no error to dismiss on ${id}`),
      );
      return;
    }

    if (mode === "search") {
      const query = flags.query?.trim() || positional.join(" ").trim();
      const hasTimeFilter = !!flags.since || !!flags.until;
      if (!query && !hasTimeFilter)
        throw new Error("--query, search text, or a date filter is required");
      const params = new URLSearchParams();
      if (query) params.set("q", query);
      if (flags.limit) params.set("limit", flags.limit);
      if (flags.since) params.set("since", flags.since);
      if (flags.until) params.set("until", flags.until);
      if (flags.workspace && flags.all === "true") {
        throw new Error("--workspace and --all cannot be used together");
      }
      if (flags.workspace) {
        const workspaceId = await resolveWorkspaceIdForCli(storage, flags.workspace);
        params.set("workspaceId", workspaceId);
      } else if (flags.all !== "true") {
        const workspaceId = await inferWorkspaceIdFromCwdForCli(storage, cwd);
        if (!workspaceId)
          throw new Error("Could not infer workspace from cwd; pass --workspace or --all");
        params.set("workspaceId", workspaceId);
      }
      const result = await call<Record<string, unknown>>(`/sessions/search${querySuffix(params)}`);
      const results = Array.isArray(result.results)
        ? (result.results as Array<{
            sessionId?: string;
            snippet?: string;
            title?: string;
            session?: Partial<Session>;
          }>)
        : [];
      output(compactSearchResult(result), () => {
        printList(
          `Search results (${results.length})`,
          results.map((searchResult) => ({
            id: searchResult.sessionId ?? "?",
            title: clipListCell(searchResult.snippet ?? searchResult.title ?? "(match)", 88),
            meta: [searchResult.session?.name ?? ""],
          })),
          { empty: "No matching sessions." },
        );
      });
      return;
    }

    if (mode === "inspect") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const result = await inspectSession(id, positional.slice(1), flags, call);
      output(inspectJsonResult(result), () => {
        writeHumanLine(result.text || "(empty)");
      });
      return;
    }

    if (mode === "delete") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const workspaceId = await resolveSessionWorkspaceId(id, call);
      const result = await call<Record<string, unknown>>(
        `/workspaces/${encodeURIComponent(workspaceId)}/sessions/${encodeURIComponent(id)}`,
        { method: "DELETE" },
      );
      output({ session_id: id, deleted: result.deleted === true }, () =>
        printSessionNotice(`deleted ${id}`),
      );
      return;
    }

    if (mode === "resume") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const path = await resolveSessionScopedPath(id, call, "/resume");
      const result = await call<Record<string, unknown>>(path, { method: "POST" });
      const session = result.session as Partial<Session> | undefined;
      const rebound = result.rebound === true;
      output(
        {
          session_id: id,
          status: session?.status ?? "ready",
          ...(session?.worktreeId ? { worktreeId: session.worktreeId } : {}),
          ...(rebound ? { rebound: true } : {}),
        },
        () => {
          printSessionNotice(`resumed ${id}`);
          if (rebound) {
            printSessionNotice("Resuming on Main checkout. The worktree is gone.");
          }
        },
      );
      return;
    }

    if (mode === "fork") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const entryId = flags.entry?.trim();
      if (!entryId) throw new Error("--entry is required");
      const workspaceId = await resolveSessionWorkspaceId(id, call);
      const result = await call<Record<string, unknown>>(
        `/workspaces/${encodeURIComponent(workspaceId)}/sessions/${encodeURIComponent(id)}/fork`,
        {
          method: "POST",
          body: { entryId, ...(flags.name ? { name: flags.name } : {}) },
        },
      );
      const session = result.session as Partial<Session> | undefined;
      output(
        {
          source_session_id: id,
          session_id: session?.id ?? null,
          status: session?.status ?? null,
          ...(session?.name ? { name: session.name } : {}),
        },
        () => printSessionNotice(`forked ${id} → ${session?.id ?? "?"}`),
      );
      return;
    }

    if (mode === "tool-output") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const toolCallId = positional[1]?.trim();
      if (!toolCallId) throw new Error("tool call id is required");
      const result = await call<Record<string, unknown>>(
        await resolveSessionScopedPath(id, call, `/tool-output/${encodeURIComponent(toolCallId)}`),
      );
      output(result, () => {
        printDetails("Tool output", [
          ["Session", codeValue(id)],
          ["Tool", codeValue(toolCallId)],
        ]);
      });
      return;
    }

    if (mode === "trace-page" || mode === "trace-outline") {
      const id = requireTarget(resolvedTargets, "session id is required");
      const params = new URLSearchParams();
      if (mode === "trace-page") {
        if (flags.cursor) params.set("cursor", flags.cursor);
        if (flags["around-entry"]) params.set("aroundEntryId", flags["around-entry"]);
        if (flags["target-events"]) params.set("targetEvents", flags["target-events"]);
        if (flags["preview-bytes"]) params.set("previewBytes", flags["preview-bytes"]);
      }
      const result = await call<Record<string, unknown>>(
        `${await resolveSessionScopedPath(id, call, `/${mode}`)}${querySuffix(params)}`,
      );
      output(withoutSessionMetadata(id, result), () => {
        if (mode === "trace-outline") {
          printTraceOutline(id, result);
          return;
        }
        printDetails("Trace page", [["Session", codeValue(id)]]);
      });
      return;
    }

    throw new Error(
      "Usage: oppi session list|get|create|import|send|abort|wait|read|events|trace|search|inspect|stop|dismiss|resume|fork|delete|tool-output|trace-page|trace-outline",
    );
  } catch (err: unknown) {
    if (callerContext.signal?.aborted) throw err;
    handleModelResolvingCliError(err, jsonOutput);
  }
}

/**
 * Import a terminal Pi session through the same route the app's tap-to-import uses.
 * The file is the source of identity; a Pi session id resolves to its file.
 */
async function importLocalSession(
  storage: LocalApiConnection,
  target: string | undefined,
  flags: Record<string, string>,
  call: SessionListApiCall,
  output: SessionCliOutput,
  cwd: string,
): Promise<void> {
  const source = target?.trim();
  if (!source) throw new Error("session file path or local id is required");

  const workspaceId = flags.workspace?.trim()
    ? await resolveWorkspaceIdForCli(storage, flags.workspace)
    : await inferWorkspaceIdFromCwdForCli(storage, cwd);
  if (!workspaceId) throw new Error("Could not infer workspace from cwd; pass --workspace");

  const resolved = await resolveImportSessionPath(source, workspaceId, flags.worktree, call, cwd);
  if ("sessionId" in resolved) {
    // A durable copy keeps no file: its Pi session id is its session id.
    output({ session_id: resolved.sessionId, workspace_id: workspaceId }, () =>
      printSessionNotice(`already imported → ${resolved.sessionId}`),
    );
    return;
  }
  const piSessionFile = resolved.path;
  const model = await resolveModelFlagForCli(storage, flags.model);
  const result = await call<{ session: Partial<Session> }>(
    `/workspaces/${encodeURIComponent(workspaceId)}/sessions`,
    {
      method: "POST",
      body: {
        piSessionFile,
        ...(flags.worktree ? { worktreeId: flags.worktree } : {}),
        ...(flags.name ? { name: flags.name } : {}),
        ...(model ? { model: model.canonicalId } : {}),
        ...(flags.engine ? { engine: flags.engine } : {}),
      },
    },
  );
  const sessionId = result.session.id;
  if (!sessionId) throw new Error("Server returned no session id");

  output({ session_id: sessionId, workspace_id: workspaceId, source_path: piSessionFile }, () =>
    printSessionNotice(`imported ${piSessionFile} → ${sessionId}`),
  );
}

/**
 * The JSONL file for a named path, or for a Pi session id: a session this workspace already
 * imported from that file (the route then returns it), the durable session it already imported
 * under that id, else an importable row in the workspace or the named worktree.
 */
async function resolveImportSessionPath(
  source: string,
  workspaceId: string,
  worktreeId: string | undefined,
  call: SessionListApiCall,
  cwd: string,
): Promise<{ path: string } | { sessionId: string }> {
  if (isSessionFilePath(source)) return { path: resolve(cwd, expandHome(source)) };

  // Cheap exact lookup first: an already-imported session still resolves by its id.
  const imported = await call<{ sessions?: Array<Partial<Session>> }>(
    `/sessions?${new URLSearchParams({ idPrefix: source, workspaceId })}`,
  );
  const existing = (imported.sessions ?? []).find((session) => session.id === source);
  const existingPath = existing?.piSessionFile ?? existing?.piSessionFiles?.[0];
  if (existingPath) return { path: existingPath };
  if (existing?.id && existing.serverDurable) return { sessionId: existing.id };

  const query = new URLSearchParams({
    status: "stopped",
    sinceMs: "0",
    // No upper bound: a file stamped ahead of this clock is still importable.
    untilMs: String(Number.MAX_SAFE_INTEGER),
  });
  if (worktreeId) query.set("worktreeId", worktreeId);
  const local = await call<{
    stopped?: Array<{ id?: string; path?: string; piSessionId?: string }>;
  }>(`/workspaces/${encodeURIComponent(workspaceId)}/sessions?${query}`);
  const importable = (local.stopped ?? []).find(
    (row) => row.piSessionId === source || row.path === source || row.id === source,
  );
  if (importable?.path) return { path: importable.path };

  throw new Error(
    `No importable Pi session '${source}' in workspace ${workspaceId}. Pass the .jsonl path, or list the workspace with 'oppi session list --workspace <workspace> --json'.`,
  );
}

function isSessionFilePath(target: string): boolean {
  return (
    target.endsWith(".jsonl") ||
    target.startsWith("~") ||
    target.startsWith(".") ||
    target.includes("/") ||
    target.includes("\\")
  );
}

async function createSession(
  storage: LocalApiConnection,
  flags: Record<string, string>,
  jsonOutput: boolean,
  output: SessionCliOutput,
  parentSessionId?: string,
): Promise<void> {
  const workspaceRef = flags.workspace?.trim();
  const promptText =
    flags.prompt === undefined ? undefined : resolvePromptInput(flags.prompt, "--prompt");
  if (!workspaceRef || promptText === undefined) {
    const message = "--workspace and --prompt are required";
    if (jsonOutput) {
      writeJsonEnvelope({ ok: false, error: { message } });
      setCapturedCliExitCode(1);
    } else {
      writeHumanLine(c.red(`  Error: ${message}`));
      writeHumanLine(
        c.dim("  Usage: oppi session create --workspace <id> --prompt <text> [--json]"),
      );
      setCapturedCliExitCode(1);
    }
    return;
  }
  const toolPolicy = resolveToolPolicyFromFlags(flags);
  const savedAgent = savedAgentReference(flags.agent);
  // A saved Agent states its own capabilities; a tool flag here used to be dropped silently.
  if (savedAgent && Object.keys(toolPolicy).length > 0) {
    throw new Error(
      "--tools, --exclude-tools and --no-tools cannot change a saved Agent's tools: they are part of its definition. Edit the Agent, or start a plain session without --agent.",
    );
  }
  const workspaceId = await resolveWorkspaceIdForCli(storage, workspaceRef);
  const prompt = attributeManagedSessionMessage(promptText, parentSessionId);
  const resolvedModel = await resolveModelFlagForCli(storage, flags.model);
  const thinking = resolveThinkingFromFlags(flags, resolvedModel?.thinkingLevel);
  const allowNestedDelegation = flags["allow-nested-delegation"] === "true";
  if (flags["auto-stop"] !== undefined && flags["no-auto-stop"] !== undefined) {
    throw new Error("Conflicting flags: --auto-stop and --no-auto-stop");
  }
  // Omitted: the server stops a child (a caller session is set) once it settles, not a root.
  const autoStop =
    flags["auto-stop"] === "true" ? true : flags["no-auto-stop"] === "true" ? false : undefined;
  const result = savedAgent
    ? await localApiRequest<{ session: Session; receipt?: Record<string, unknown> }>(
        storage,
        `/agents/${encodeURIComponent(savedAgent)}/sessions`,
        {
          method: "POST",
          body: {
            prompt: { text: prompt },
            target: {
              workspaceId,
              ...(flags.worktree ? { worktreeId: flags.worktree } : {}),
            },
            ...(flags.name ? { sessionName: flags.name } : {}),
            // A saved Agent's capabilities are its own; only the model is a launch choice.
            ...(resolvedModel || thinking
              ? {
                  overrides: {
                    ...(resolvedModel ? { model: resolvedModel.canonicalId } : {}),
                    ...(thinking ? { thinkingLevel: thinking } : {}),
                  },
                }
              : {}),
            ...(parentSessionId ? { parentSessionId } : {}),
            ...(allowNestedDelegation ? { allowNestedDelegation: true } : {}),
            ...(autoStop !== undefined ? { autoStop } : {}),
            ...(flags.engine ? { engine: flags.engine } : {}),
            ...(flags["idempotency-key"] ? { idempotencyKey: flags["idempotency-key"] } : {}),
          },
        },
      )
    : await localApiRequest<{ session: Session; prompted?: boolean }>(
        storage,
        `/workspaces/${encodeURIComponent(workspaceId)}/sessions`,
        {
          method: "POST",
          body: {
            prompt: prompt,
            ...(flags.name ? { name: flags.name } : {}),
            ...(resolvedModel ? { model: resolvedModel.canonicalId } : {}),
            ...(thinking ? { thinking } : {}),
            ...toolPolicy,
            ...(flags.worktree ? { worktreeId: flags.worktree } : {}),
            ...(parentSessionId ? { parentSessionId } : {}),
            ...(allowNestedDelegation ? { allowNestedDelegation: true } : {}),
            ...(autoStop !== undefined ? { autoStop } : {}),
            ...(flags.engine ? { engine: flags.engine } : {}),
            ...(flags["idempotency-key"] ? { launchIdempotencyKey: flags["idempotency-key"] } : {}),
          },
        },
      );
  output({ session_id: result.session.id }, () =>
    printSessionNotice(`session ${result.session.id} created in ${workspaceId}`),
  );
}

export function resolvePromptInput(value: string | undefined, flag: "--prompt" | "--text"): string {
  if (value === undefined) throw new Error(`${flag} is required`);
  const text = value === "@-" ? readFileSync(0, "utf-8") : value;
  if (!text.trim()) throw new Error(`${flag} must not be empty`);
  return text;
}

/** The help topics declare these aliases; the runner has already refused undeclared flags. */
function normalizeSessionFlagAliases(
  mode: string,
  flags: Record<string, string>,
): Record<string, string> {
  const aliases =
    mode === "inspect"
      ? ([["turn", "turns"]] as const)
      : mode === "wait"
        ? ([
            ["until", "for"],
            ["interval", "poll"],
          ] as const)
        : [];
  if (aliases.length === 0) return flags;

  const normalized = { ...flags };
  for (const [alias, canonical] of aliases) {
    if (!Object.hasOwn(normalized, alias)) continue;
    if (Object.hasOwn(normalized, canonical)) {
      throw new Error(`Conflicting flags: --${alias} and --${canonical}`);
    }
    normalized[canonical] = normalized[alias] ?? "true";
    delete normalized[alias];
  }
  return normalized;
}

function sessionTargetsForMode(mode: string, positional: string[]): string[] {
  if (mode === "wait") {
    return positional.map((value) => value.trim()).filter(Boolean);
  }
  if (
    [
      "get",
      "send",
      "abort",
      "read",
      "events",
      "trace",
      "inspect",
      "stop",
      "dismiss",
      "delete",
      "resume",
      "fork",
      "tool-output",
      "trace-page",
      "trace-outline",
    ].includes(mode)
  ) {
    const id = positional[0]?.trim();
    return id ? [id] : [];
  }
  return [];
}

function requireTarget(targets: string[], message: string): string {
  const value = targets[0];
  if (!value) throw new Error(message);
  return value;
}

function querySuffix(params: URLSearchParams): string {
  const query = params.toString();
  return query ? `?${query}` : "";
}

function compactSearchResult(result: Record<string, unknown>): Record<string, unknown> {
  const rows = Array.isArray(result.results) ? result.results : [];
  return {
    ...(typeof result.query === "string" ? { query: result.query } : {}),
    ...(typeof result.totalResults === "number" ? { total_results: result.totalResults } : {}),
    ...(typeof result.sort === "string" ? { sort: result.sort } : {}),
    results: rows.map((value) => {
      const row = isRecord(value) ? value : {};
      return {
        session_id: typeof row.sessionId === "string" ? row.sessionId : null,
        workspace_id: typeof row.workspaceId === "string" ? row.workspaceId : null,
        title: typeof row.title === "string" ? row.title : null,
        snippet: typeof row.snippet === "string" ? row.snippet : null,
        rank: typeof row.rank === "number" ? row.rank : null,
        updated_at_ms: typeof row.updatedAtMs === "number" ? row.updatedAtMs : null,
      };
    }),
  };
}

function withoutSessionMetadata(
  sessionId: string,
  result: Record<string, unknown>,
): Record<string, unknown> {
  const compact: Record<string, unknown> = { ...result, session_id: sessionId };
  delete compact.session;
  return compact;
}

async function resolveSessionWorkspaceId(id: string, call: SessionListApiCall): Promise<string> {
  const result = await call<{ session?: Partial<Session> }>(`/sessions/${encodeURIComponent(id)}`);
  const workspaceId = result.session?.workspaceId?.trim();
  if (!workspaceId) throw new Error("Session has no workspaceId");
  return workspaceId;
}

async function resolveSessionScopedPath(
  id: string,
  call: SessionListApiCall,
  suffix: string,
): Promise<string> {
  const workspaceId = await resolveSessionWorkspaceId(id, call);
  return `/workspaces/${encodeURIComponent(workspaceId)}/sessions/${encodeURIComponent(id)}${suffix}`;
}

function savedAgentReference(agent: string | undefined): string | undefined {
  const normalized = agent?.trim();
  if (!normalized || normalized === "default" || normalized === "workspace_default")
    return undefined;
  return normalized;
}

function formatWaitProgress(snapshot: WaitProgressSnapshot): string {
  const elapsed = Math.max(1, Math.round(snapshot.elapsedMs / 1000));
  const rows = snapshot.sessions.map((session) => {
    const dialogs =
      session.pendingDialogs !== undefined ? ` dialogs=${session.pendingDialogs}` : "";
    const wake = session.pendingWake ? " wake=pending" : "";
    return `    ${session.sessionId}  ${session.status ?? "?"}  tools=${session.toolsThisTurn}${dialogs}${wake}`;
  });
  return [`  still waiting (${elapsed}s)`, ...rows].join("\n");
}

function progressJsonSnapshot(snapshot: WaitProgressSnapshot): Record<string, unknown> {
  return {
    ts: snapshot.ts,
    elapsed_ms: snapshot.elapsedMs,
    sessions: snapshot.sessions.map((session) => ({
      session_id: session.sessionId,
      status: session.status ?? null,
      ...(session.programStatus ? { program_status: session.programStatus } : {}),
      ...(session.pendingWake ? { pending_wake: true } : {}),
      tools_this_turn: session.toolsThisTurn,
      ...(session.pendingDialogs !== undefined ? { pending_dialogs: session.pendingDialogs } : {}),
    })),
  };
}

/**
 * OSC 7501 goes to the terminal the user is looking at: stderr, else stdout, only when a TTY.
 * `--json` owns stdout for its envelope, so it reports through a TTY stderr or not at all.
 */
function controllingTerminalStream(jsonOutput: boolean): ProgramStatusStream | undefined {
  if (process.stderr.isTTY) return process.stderr;
  if (!jsonOutput && process.stdout.isTTY) return process.stdout;
  return undefined;
}
