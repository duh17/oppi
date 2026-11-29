import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { createAgentScheduleDispatchHooks } from "../src/agent-schedule-dispatch.js";
import { AgentScheduleRunner, dueSlotKeysForSchedule } from "../src/agent-schedule-runner.js";
import type { AgentDefinition } from "../src/agent-launch-service.js";
import { AgentScheduleStore } from "../src/agent-schedules.js";
import type { AgentSchedule, AgentScheduleAction } from "../src/agent-schedules.js";
import type { Session, Workspace } from "../src/types.js";

function makeSession(overrides: Partial<Session> = {}): Session {
  return {
    id: "sess-1",
    status: "ready",
    createdAt: 1,
    lastActivity: 1,
    messageCount: 0,
    tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
    runtime: "oppi",
    ...overrides,
  };
}

describe("agent schedule runner", () => {
  let dataDir: string;
  let store: AgentScheduleStore;
  let sessions: Session[];
  let startSession: ReturnType<typeof vi.fn>;
  let sendPrompt: ReturnType<typeof vi.fn>;
  const workspace: Workspace = { id: "ws-1", name: "Workspace" } as Workspace;

  beforeEach(() => {
    dataDir = mkdtempSync(join(tmpdir(), "oppi-agent-schedule-runner-"));
    store = new AgentScheduleStore(dataDir);
    sessions = [];
    startSession = vi.fn(async (sessionId: string) => makeSession({ id: sessionId }));
    sendPrompt = vi.fn(async () => undefined);
  });

  afterEach(() => {
    store.close();
    rmSync(dataDir, { recursive: true, force: true });
  });

  function storage(resolvedAgent?: {
    id: string;
    version: number;
    status: "active";
    definition: AgentDefinition;
  }) {
    return {
      getAgentScheduleStore: () => store,
      getWorkspace: vi.fn((workspaceId: string) =>
        workspaceId === workspace.id ? workspace : undefined,
      ),
      getDataDir: vi.fn(() => dataDir),
      getSession: vi.fn((sessionId: string) =>
        sessions.find((session) => session.id === sessionId),
      ),
      createSession: vi.fn((name?: string, model?: string) => {
        const session = makeSession({ id: `sess-${sessions.length + 1}`, name, model });
        sessions.push(session);
        return session;
      }),
      saveSession: vi.fn((session: Session) => {
        const index = sessions.findIndex((candidate) => candidate.id === session.id);
        if (index >= 0) sessions[index] = session;
        else sessions.push(session);
      }),
      deleteSession: vi.fn((sessionId: string) => {
        const index = sessions.findIndex((session) => session.id === sessionId);
        if (index < 0) return false;
        sessions.splice(index, 1);
        return true;
      }),
      listSessions: vi.fn(() => sessions),
      findSessionByLaunchIdempotencyKey: vi.fn((key: string) =>
        sessions.find((session) => session.launch?.idempotencyKey === key),
      ),
      claimSessionLaunchRecovery: vi.fn(() => undefined),
      getAgentDefinitionStore: vi.fn(() => ({
        resolveAgent: vi.fn(() => resolvedAgent),
      })),
    };
  }

  function action(prompt = "Run the checks"): AgentScheduleAction {
    return {
      type: "new_session",
      workspaceId: workspace.id,
      prompt,
      name: "Scheduled check",
    };
  }

  it("materializes and dispatches an at schedule once", async () => {
    const schedule = store.createSchedule(
      {
        name: "Morning check",
        trigger: { type: "at", at: 1_000, timeZone: "UTC" },
        action: action(),
      },
      500,
    );
    const samples: Array<{ name: string; fields: unknown; tags?: Record<string, string> }> = [];
    const runner = new AgentScheduleRunner({
      storage: storage(),
      sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
      ensureSessionContextWindow: (session) => session,
      nowMs: () => 2_000,
      metrics: {
        record(name: string, fields: unknown, tags?: Record<string, string>) {
          samples.push({ name, fields, tags });
        },
      } as never,
    });

    await runner.runOnce();
    await runner.runOnce();

    expect(samples).toEqual([
      {
        name: "server.schedule_run",
        fields: { duration_ms: 0 },
        tags: { status: "ok", run_kind: "due" },
      },
    ]);
    expect(startSession).toHaveBeenCalledTimes(1);
    expect(sendPrompt).toHaveBeenCalledTimes(1);
    expect(store.listRunSummaries(schedule.id)).toEqual([
      expect.objectContaining({
        status: "completed",
        slotKey: "at:1000",
        sessionId: sessions[0]?.id,
      }),
    ]);
    expect(sessions[0]?.launch?.source).toBe("schedule");
    expect(sessions[0]?.launch?.schedule).toMatchObject({ scheduleId: schedule.id });
    expect(sessions[0]?.launch?.modelPolicy).toBeUndefined();
    expect(store.getSchedule(schedule.id)?.status).toBe("archived");

    // Restoring the finished one-time schedule must not fire its slot again.
    store.restoreSchedule(schedule.id, 3_000);
    await runner.runOnce();
    expect(startSession).toHaveBeenCalledTimes(1);
    expect(store.listRuns(schedule.id)).toHaveLength(1);
  });

  it("starts a run on the engine its schedule names, else on the server's default at that run", async () => {
    let durableOn = true;
    const runner = new AgentScheduleRunner({
      storage: storage(),
      sessions: { startSession, sendPrompt, durableSessionsAvailable: () => durableOn },
      ensureSessionContextWindow: (session) => session,
      nowMs: () => 2_000,
    });
    const schedule = (name: string, engine?: "classic" | "durable") =>
      store.createSchedule(
        {
          name,
          trigger: { type: "at", at: 1_000, timeZone: "UTC" },
          action: { ...action(), name, ...(engine ? { engine } : {}) },
        },
        500,
      );
    const durableByName = () =>
      Object.fromEntries(
        sessions.map((session) => [session.name, session.serverDurable !== undefined]),
      );

    schedule("no engine");
    schedule("classic", "classic");
    await runner.runOnce();
    expect(durableByName()).toEqual({ "no engine": true, classic: false });

    // Durable Sessions turned off: the next schedule that names no engine runs classic.
    durableOn = false;
    schedule("no engine, off");
    await runner.runOnce();
    expect(durableByName()).toMatchObject({ "no engine, off": false });
  });

  it("records a due run during a restart drain and dispatches it after", async () => {
    const schedule = store.createSchedule(
      {
        name: "Morning check",
        trigger: { type: "at", at: 1_000, timeZone: "UTC" },
        action: action(),
      },
      500,
    );
    let draining = true;
    const deps = {
      storage: storage(),
      sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
      ensureSessionContextWindow: (session: Session) => session,
      nowMs: () => 2_000,
      dispatchPaused: () => draining,
    };

    await new AgentScheduleRunner(deps).runOnce();
    expect(startSession).not.toHaveBeenCalled();
    expect(store.listRuns(schedule.id).map((run) => run.status)).toEqual(["pending"]);

    // The restarted server's first tick.
    draining = false;
    await new AgentScheduleRunner(deps).runOnce();
    expect(startSession).toHaveBeenCalledTimes(1);
    expect(store.listRuns(schedule.id).map((run) => run.status)).toEqual(["completed"]);
  });

  it("runs nothing while the Schedules switch is off, and resumes at the next slot without catching up", async () => {
    const hour = 3_600_000;
    const every = store.createSchedule(
      {
        name: "Hourly",
        trigger: { type: "every", intervalMs: hour, timeZone: "UTC" },
        action: action(),
      },
      0,
    );
    const oneShot = store.createSchedule(
      { name: "Once", trigger: { type: "at", at: 1.5 * hour, timeZone: "UTC" }, action: action() },
      0,
    );
    let now = hour + 1_000;
    let on = false;
    const runner = new AgentScheduleRunner({
      storage: storage(),
      sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
      ensureSessionContextWindow: (session: Session) => session,
      nowMs: () => now,
      schedulesOn: () => on,
    });
    const slots = () =>
      [every.id, oneShot.id].flatMap((id) => store.listRuns(id).map((run) => run.slotKey));

    // Off: the hourly slot and the one-shot come due and nothing is recorded or run.
    await runner.runOnce();
    now = 1.75 * hour;
    await runner.runOnce();
    expect(slots()).toEqual([]);
    expect(startSession).not.toHaveBeenCalled();

    // Back on: the slots that came due while off are not caught up.
    on = true;
    await runner.runOnce();
    expect(slots()).toEqual([]);

    // The next slot fires.
    now = 2 * hour + 1_000;
    await runner.runOnce();
    expect(slots()).toEqual([`every:${2 * hour}`]);
    expect(startSession).toHaveBeenCalledTimes(1);
  });

  it("drains the active dispatch and starts no more work after stop", async () => {
    const scheduleIds: string[] = [];
    for (const name of ["First", "Second"]) {
      const schedule = store.createSchedule(
        { name, trigger: { type: "at", at: 1_000, timeZone: "UTC" }, action: action() },
        500,
      );
      scheduleIds.push(schedule.id);
    }
    let release: (() => void) | undefined;
    const gate = new Promise<void>((resolve) => {
      release = resolve;
    });
    startSession.mockImplementation(async (sessionId: string) => {
      await gate;
      return makeSession({ id: sessionId });
    });
    const runner = new AgentScheduleRunner({
      storage: storage(),
      sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
      ensureSessionContextWindow: (session) => session,
      nowMs: () => 2_000,
    });
    const tick = runner.runOnce();
    await vi.waitFor(() => expect(startSession).toHaveBeenCalledTimes(1));
    let stopped = false;
    const stop = runner.stop().then(() => {
      stopped = true;
    });
    await runner.runOnce();
    expect(stopped).toBe(false);
    expect(startSession).toHaveBeenCalledTimes(1);
    release?.();
    await Promise.all([tick, stop]);
    expect(stopped).toBe(true);
    await runner.runOnce();
    expect(startSession).toHaveBeenCalledTimes(1);
    expect(scheduleIds.flatMap((id) => store.listRuns(id).map((run) => run.status)).sort()).toEqual(
      ["completed", "pending"],
    );
  });

  it("applies a schedule thinking override to the launched session", async () => {
    const schedule = store.createSchedule(
      {
        name: "Deep thinking check",
        trigger: { type: "at", at: 1_000, timeZone: "UTC" },
        action: { ...action(), thinkingLevel: "high" },
      },
      500,
    );
    const runner = new AgentScheduleRunner({
      storage: storage(),
      sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
      ensureSessionContextWindow: (session) => session,
      nowMs: () => 2_000,
    });

    await runner.runOnce();

    expect(store.listRunSummaries(schedule.id)).toEqual([
      expect.objectContaining({ status: "completed" }),
    ]);
    expect(sessions[0]).toMatchObject({
      thinkingLevel: "high",
      launch: { thinkingLevel: "high" },
    });
  });

  it("marks explicitly modeled schedule launches as fail-closed", async () => {
    const schedule = store.createSchedule(
      {
        name: "Pinned model check",
        trigger: { type: "at", at: 1_000, timeZone: "UTC" },
        action: { ...action(), model: "ds4/deepseek-v4-flash" },
      },
      500,
    );
    startSession.mockImplementationOnce(async (sessionId: string) => {
      const session = sessions.find((candidate) => candidate.id === sessionId);
      expect(session?.launch?.modelPolicy).toBe("required");
      throw new Error('Required model "ds4/deepseek-v4-flash" is not available');
    });
    const runner = new AgentScheduleRunner({
      storage: storage(),
      sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
      ensureSessionContextWindow: (session) => session,
      nowMs: () => 2_000,
    });

    await runner.runOnce();

    expect(sendPrompt).not.toHaveBeenCalled();
    expect(store.listRunSummaries(schedule.id)).toEqual([
      expect.objectContaining({
        status: "failed",
        error: 'Required model "ds4/deepseek-v4-flash" is not available',
      }),
    ]);
    expect(sessions[0]).toMatchObject({
      status: "error",
      model: "ds4/deepseek-v4-flash",
      launch: {
        modelPolicy: "required",
        status: "failed",
        promptDispatch: "not_sent",
        promptError: 'Required model "ds4/deepseek-v4-flash" is not available',
      },
    });
    // A failed one-time slot stays in Active, where the failure is visible and can be rerun.
    expect(store.getSchedule(schedule.id)?.status).toBe("active");
  });

  it("names the refused launch in the failed run error and the dispatch log", async () => {
    const schedule = store.createSchedule(
      {
        name: "Wrong runtime digest",
        trigger: { type: "at", at: 1_000, timeZone: "UTC" },
        action: { ...action(), agentId: "agent-1" },
      },
      500,
    );
    const resolvedAgent = {
      id: "agent-1",
      version: 1,
      status: "active" as const,
      definition: {
        name: "Wrong runtime digest",
        launchConstraints: { requiredRuntime: "sandbox" as const },
      },
    };
    // The runner binds its logger at import time. Pre-commit runs with OPPI_LOG_LEVEL=error,
    // which would suppress the warn event unless the runner is reloaded at warn level.
    const previousLogLevel = process.env.OPPI_LOG_LEVEL;
    process.env.OPPI_LOG_LEVEL = "warn";
    vi.resetModules();
    const stderr = vi.spyOn(process.stderr, "write").mockImplementation(() => true);
    let logged = "";
    try {
      const { AgentScheduleRunner: FreshRunner } = await import("../src/agent-schedule-runner.js");
      const runner = new FreshRunner({
        storage: {
          ...storage(resolvedAgent),
          getWorkspace: vi.fn(() => ({ ...workspace, hostMount: process.cwd() }) as Workspace),
        },
        sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
        ensureSessionContextWindow: (session) => session,
        nowMs: () => 2_000,
      });

      await runner.runOnce();
      logged = stderr.mock.calls.map(([chunk]) => String(chunk)).join("");
    } finally {
      stderr.mockRestore();
      if (previousLogLevel === undefined) delete process.env.OPPI_LOG_LEVEL;
      else process.env.OPPI_LOG_LEVEL = previousLogLevel;
      vi.resetModules();
    }

    expect(startSession).not.toHaveBeenCalled();
    expect(store.listRunSummaries(schedule.id)).toEqual([
      expect.objectContaining({
        status: "failed",
        error: "agent_workspace_incompatible",
      }),
    ]);
    expect(logged).toContain("agent_schedule_runner.dispatch.failed");
    expect(logged).toContain("agent_workspace_incompatible");
  });

  it("does not broadcast a discarded scheduled launch shell", async () => {
    const schedule = store.createSchedule(
      {
        name: "Constrained check",
        trigger: { type: "at", at: 1_000, timeZone: "UTC" },
        action: { ...action(), agentId: "agent-1" },
      },
      500,
    );
    const resolvedAgent = {
      id: "agent-1",
      version: 1,
      status: "active" as const,
      definition: {
        name: "Constrained check",
        launchConstraints: { allowedWorkspaceIds: ["other-workspace"] },
      },
    };
    const appEvents = {
      emitSessionCreated: vi.fn(),
      emitSessionSummary: vi.fn(),
    };
    const dispatchStorage = storage(resolvedAgent);
    const run = store.createDueRun(schedule.id, "at:1000", 1_000);
    const claimed = store.claimReadyRuns({
      now: 1_000,
      ownerId: "worker-a",
      leaseMs: 500,
      limit: 1,
      runIds: [run.id],
    })[0];

    await store
      .dispatchClaimedRun(
        claimed.id,
        createAgentScheduleDispatchHooks(
          {
            storage: dispatchStorage,
            sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
            ensureSessionContextWindow: (session) => session,
            appEvents,
          },
          "worker-a",
        ),
        { leaseOwner: "worker-a", now: 1_000 },
      )
      .catch(() => undefined);

    expect(appEvents.emitSessionCreated).not.toHaveBeenCalled();
    expect(appEvents.emitSessionSummary).not.toHaveBeenCalled();
    expect(sessions).toHaveLength(0);
    expect(store.getRun(run.id)).toMatchObject({ status: "failed" });
  });

  it("does not let the automatic runner claim manual runs", async () => {
    const schedule = store.createSchedule(
      {
        name: "Manual check",
        trigger: { type: "at", at: 1_000, timeZone: "UTC" },
        action: action(),
      },
      500,
    );
    store.createManualRun(schedule.id, "human-button", 1_000);
    const runner = new AgentScheduleRunner({
      storage: storage(),
      sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
      ensureSessionContextWindow: (session) => session,
      nowMs: () => 900,
    });

    await runner.runOnce();

    expect(startSession).not.toHaveBeenCalled();
    expect(store.listRunSummaries(schedule.id)).toEqual([
      expect.objectContaining({ kind: "manual", status: "pending" }),
    ]);
  });

  it("matches daily cron schedules in their configured time zone", () => {
    const schedule = store.createSchedule(
      {
        name: "Daily review",
        trigger: {
          type: "cron",
          expression: "0 7 * * *",
          timeZone: "America/Los_Angeles",
        },
        action: action(),
      },
      Date.parse("2026-06-28T00:00:00Z"),
    );
    const dueNow = Date.parse("2026-06-29T14:00:30Z");
    const notDue = Date.parse("2026-06-29T13:59:30Z");

    expect(dueSlotKeysForSchedule(schedule, dueNow)).toEqual([
      `cron:${Date.parse("2026-06-29T14:00:00Z")}`,
    ]);
    expect(dueSlotKeysForSchedule(schedule, notDue)).toEqual([]);
  });

  function cronSchedule(expression: string, timeZone: string, createdAt: string) {
    return store.createSchedule(
      { name: expression, trigger: { type: "cron", expression, timeZone }, action: action() },
      Date.parse(createdAt),
    );
  }

  // Every cron slot due across [from, to) at one-minute ticks.
  function dueSlotsBetween(schedule: AgentSchedule, from: string, to: string): string[] {
    const slots: string[] = [];
    for (let t = Date.parse(from); t < Date.parse(to); t += 60_000) {
      slots.push(...dueSlotKeysForSchedule(schedule, t));
    }
    return slots;
  }

  it("runs a repeated fall-back wall-clock minute only on its first occurrence", () => {
    // 2026-11-01 02:00 PDT -> 01:00 PST: local 01:00-01:59 happens at 08:00Z and again at 09:00Z.
    const daily = cronSchedule("30 1 * * *", "America/Los_Angeles", "2026-10-31T00:00:00Z");
    const firstOccurrence = Date.parse("2026-11-01T08:30:00Z");
    expect(dueSlotKeysForSchedule(daily, firstOccurrence)).toEqual([`cron:${firstOccurrence}`]);
    expect(dueSlotKeysForSchedule(daily, Date.parse("2026-11-01T09:30:00Z"))).toEqual([]);
    expect(dueSlotsBetween(daily, "2026-11-01T00:00:00Z", "2026-11-02T00:00:00Z")).toEqual([
      `cron:${firstOccurrence}`,
    ]);

    const quarterHourly = cronSchedule(
      "*/15 * * * *",
      "America/Los_Angeles",
      "2026-10-31T00:00:00Z",
    );
    const slots = dueSlotsBetween(quarterHourly, "2026-11-01T07:00:00Z", "2026-11-01T11:00:00Z");
    const localHourMinutes = slots.map((slot) =>
      new Date(Number(slot.slice(5))).toLocaleTimeString("en-GB", {
        timeZone: "America/Los_Angeles",
        hour: "2-digit",
        minute: "2-digit",
      }),
    );
    // 00:00-02:59 PDT/PST wall clock spans four UTC hours: 00:00 PDT .. 03:00 PST.
    expect(localHourMinutes).toEqual([
      "00:00",
      "00:15",
      "00:30",
      "00:45",
      "01:00",
      "01:15",
      "01:30",
      "01:45",
      "02:00",
      "02:15",
      "02:30",
      "02:45",
    ]);
    expect(new Set(slots).size).toBe(slots.length);
  });

  it("leaves non-repeated minutes and zones without DST untouched", () => {
    const outsideRepeat = cronSchedule("30 3 * * *", "America/Los_Angeles", "2026-10-31T00:00:00Z");
    const threeThirty = Date.parse("2026-11-01T11:30:00Z");
    expect(dueSlotKeysForSchedule(outsideRepeat, threeThirty)).toEqual([`cron:${threeThirty}`]);

    const normalDay = cronSchedule("30 1 * * *", "America/Los_Angeles", "2026-10-31T00:00:00Z");
    const normalDayRun = Date.parse("2026-11-03T09:30:00Z");
    expect(dueSlotKeysForSchedule(normalDay, normalDayRun)).toEqual([`cron:${normalDayRun}`]);

    const utc = cronSchedule("30 1 * * *", "UTC", "2026-10-31T00:00:00Z");
    const utcRun = Date.parse("2026-11-01T01:30:00Z");
    expect(dueSlotKeysForSchedule(utc, utcRun)).toEqual([`cron:${utcRun}`]);
    expect(dueSlotKeysForSchedule(utc, Date.parse("2026-11-01T02:30:00Z"))).toEqual([]);
  });

  it("still runs the repeated minute when the schedule was created after its first occurrence", () => {
    const created = cronSchedule("30 1 * * *", "America/Los_Angeles", "2026-11-01T08:45:00Z");
    const secondOccurrence = Date.parse("2026-11-01T09:30:00Z");
    expect(dueSlotKeysForSchedule(created, Date.parse("2026-11-01T08:30:00Z"))).toEqual([]);
    expect(dueSlotKeysForSchedule(created, secondOccurrence)).toEqual([`cron:${secondOccurrence}`]);
  });

  it("runs once across a 30-minute fall-back shift", () => {
    // Lord Howe: 2026-04-05 02:00 +11 -> 01:30 +10:30; local 01:30-01:59 occurs twice.
    const schedule = cronSchedule("45 1 * * *", "Australia/Lord_Howe", "2026-04-01T00:00:00Z");
    expect(dueSlotsBetween(schedule, "2026-04-04T12:00:00Z", "2026-04-05T12:00:00Z")).toEqual([
      `cron:${Date.parse("2026-04-04T14:45:00Z")}`,
    ]);
  });

  it("skips a spring-forward gap", () => {
    const springForward = store.createSchedule(
      {
        name: "Missing local time",
        trigger: {
          type: "cron",
          expression: "30 2 * * *",
          timeZone: "America/New_York",
        },
        action: action(),
      },
      Date.parse("2026-03-07T00:00:00Z"),
    );

    expect(dueSlotKeysForSchedule(springForward, Date.parse("2026-03-08T06:30:00Z"))).toEqual([]);
    expect(dueSlotKeysForSchedule(springForward, Date.parse("2026-03-08T07:30:00Z"))).toEqual([]);
  });

  it("recovers after dispatch succeeds but run completion loses its lease", async () => {
    const schedule = store.createSchedule(
      {
        name: "Recover dispatched launch",
        trigger: { type: "at", at: 1_000, timeZone: "UTC" },
        action: action("Send exactly once"),
      },
      500,
    );
    const run = store.createDueRun(schedule.id, "at:1000", 1_000);
    const firstClaim = store.claimReadyRuns({
      now: 1_000,
      ownerId: "worker-a",
      leaseMs: 500,
      limit: 1,
      runIds: [run.id],
    })[0];
    let recoveredClaimId: string | undefined;
    sendPrompt.mockImplementationOnce(async () => {
      const recovered = store.claimReadyRuns({
        now: 2_000,
        ownerId: "worker-b",
        leaseMs: 10_000,
        limit: 1,
        runIds: [run.id],
      });
      expect(recovered).toEqual([
        expect.objectContaining({ id: run.id, status: "claimed", leaseOwner: "worker-b" }),
      ]);
      recoveredClaimId = recovered[0]?.id;
    });
    const dispatchStorage = storage();

    await expect(
      store.dispatchClaimedRun(
        firstClaim.id,
        createAgentScheduleDispatchHooks(
          {
            storage: dispatchStorage,
            sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
            ensureSessionContextWindow: (session) => session,
          },
          "worker-a",
        ),
        { leaseOwner: "worker-a", now: 1_000 },
      ),
    ).rejects.toThrow("lease was lost");

    expect(recoveredClaimId).toBe(run.id);
    expect(startSession).toHaveBeenCalledTimes(1);
    expect(sendPrompt).toHaveBeenCalledTimes(1);
    expect(sessions).toHaveLength(1);
    expect(sessions[0]?.launch?.promptDispatch).toBe("delivered");

    store.close();
    store = new AgentScheduleStore(dataDir);
    const recoveredRun = store.getRun(run.id);
    expect(recoveredRun).toMatchObject({ status: "claimed", leaseOwner: "worker-b" });

    await store.dispatchClaimedRun(
      recoveredRun?.id ?? "missing",
      createAgentScheduleDispatchHooks(
        {
          storage: dispatchStorage,
          sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
          ensureSessionContextWindow: (session) => session,
        },
        "worker-b",
      ),
      { leaseOwner: "worker-b", now: 2_000 },
    );

    expect(startSession).toHaveBeenCalledTimes(1);
    expect(sendPrompt).toHaveBeenCalledTimes(1);
    expect(store.getRun(run.id)).toMatchObject({
      status: "completed",
      result: { existing: true, promptDispatch: "delivered", sessionId: sessions[0]?.id },
    });
  });

  it("does not materialize the current cron minute when created after the slot started", () => {
    const slotStart = Date.parse("2026-06-29T14:00:00Z");
    const schedule = store.createSchedule(
      {
        name: "Daily review",
        trigger: {
          type: "cron",
          expression: "0 7 * * *",
          timeZone: "America/Los_Angeles",
        },
        action: action(),
      },
      slotStart + 30_000,
    );

    expect(dueSlotKeysForSchedule(schedule, slotStart + 45_000)).toEqual([]);
  });

  it("waits one interval before the first every run", () => {
    const schedule = store.createSchedule(
      {
        name: "Every hour",
        trigger: { type: "every", intervalMs: 3_600_000, timeZone: "UTC" },
        action: action(),
      },
      1_000,
    );

    expect(dueSlotKeysForSchedule(schedule, 1_000)).toEqual([]);
    expect(dueSlotKeysForSchedule(schedule, 3_601_000)).toEqual(["every:3601000"]);
  });

  describe("cron catch-up across missed ticks", () => {
    const minuteM = Date.parse("2026-06-29T12:30:00Z");
    const slotM = `cron:${minuteM}`;

    function cronRunner(clock: { now: number }) {
      return new AgentScheduleRunner({
        storage: storage(),
        sessions: { startSession, sendPrompt, durableSessionsAvailable: () => false },
        ensureSessionContextWindow: (session) => session,
        nowMs: () => clock.now,
      });
    }

    function createCron(expression: string) {
      return store.createSchedule(
        {
          name: expression,
          trigger: { type: "cron", expression, timeZone: "UTC" },
          action: action(),
        },
        Date.parse("2026-06-29T00:00:00Z"),
      );
    }

    function slotKeys(scheduleId: string): string[] {
      return store
        .listRuns(scheduleId)
        .map((run) => run.slotKey)
        .sort();
    }

    it("runs a cron minute that passed while a dispatch was in flight, exactly once", async () => {
      const cron = createCron("30 12 * * *");
      const busy = store.createSchedule(
        {
          name: "Slow start",
          trigger: { type: "at", at: minuteM - 90_000, timeZone: "UTC" },
          action: action("slow"),
        },
        minuteM - 3_600_000,
      );
      let release: (() => void) | undefined;
      const gate = new Promise<void>((resolve) => {
        release = resolve;
      });
      startSession.mockImplementationOnce(async (sessionId: string) => {
        await gate;
        return makeSession({ id: sessionId });
      });
      const clock = { now: minuteM - 60_000 };
      const runner = cronRunner(clock);

      const dispatch = runner.runOnce();
      await vi.waitFor(() => expect(startSession).toHaveBeenCalledTimes(1));

      // The M tick lands while the slow dispatch still holds the runner.
      // runOnce hands back the in-flight dispatch, so this tick is not awaited.
      clock.now = minuteM + 5_000;
      const skipped = runner.runOnce();
      expect(slotKeys(cron.id)).toEqual([]);

      release?.();
      await Promise.all([dispatch, skipped]);
      clock.now = minuteM + 65_000;
      await runner.runOnce();
      clock.now = minuteM + 125_000;
      await runner.runOnce();

      expect(slotKeys(cron.id)).toEqual([slotM]);
      expect(store.listRuns(cron.id).map((run) => run.status)).toEqual(["completed"]);
      expect(slotKeys(busy.id)).toEqual(["at:" + (minuteM - 90_000)]);
      expect(startSession).toHaveBeenCalledTimes(2);
    });

    it("runs the minute a tick jumped over, exactly once", async () => {
      const cron = createCron("30 12 * * *");
      const clock = { now: minuteM - 30_000 };
      const runner = cronRunner(clock);
      await runner.runOnce();

      clock.now = minuteM + 70_000;
      await runner.runOnce();
      clock.now = minuteM + 130_000;
      await runner.runOnce();

      expect(slotKeys(cron.id)).toEqual([slotM]);
      expect(startSession).toHaveBeenCalledTimes(1);
    });

    it("does not backfill minutes before the first tick", async () => {
      const cron = createCron("30 12 * * *");
      await cronRunner({ now: minuteM + 20_000 }).runOnce();
      expect(slotKeys(cron.id)).toEqual([slotM]);

      const earlier = createCron("29 12 * * *");
      await cronRunner({ now: minuteM + 20_000 }).runOnce();
      expect(slotKeys(earlier.id)).toEqual([]);
    });

    it("runs only the latest matching minute after a longer gap", async () => {
      const everyMinute = createCron("* * * * *");
      const clock = { now: minuteM };
      const runner = cronRunner(clock);
      await runner.runOnce();

      // A laptop-sleep sized gap: two and a half hours between ticks.
      const resumed = minuteM + 150 * 60_000;
      clock.now = resumed + 10_000;
      await runner.runOnce();

      expect(slotKeys(everyMinute.id)).toEqual([`cron:${minuteM}`, `cron:${resumed}`].sort());
    });

    it("coalesces an every-minute cron across a missed window into one run", async () => {
      const everyMinute = createCron("* * * * *");
      const clock = { now: minuteM };
      const runner = cronRunner(clock);
      await runner.runOnce();

      clock.now = minuteM + 3 * 60_000 + 10_000;
      await runner.runOnce();

      expect(slotKeys(everyMinute.id)).toEqual(
        [`cron:${minuteM}`, `cron:${minuteM + 3 * 60_000}`].sort(),
      );
    });

    it("runs the one matching minute missed inside the window", async () => {
      const cron = createCron("30 12 * * *");
      const clock = { now: minuteM - 90_000 };
      const runner = cronRunner(clock);
      await runner.runOnce();

      clock.now = minuteM + 4 * 60_000 + 10_000;
      await runner.runOnce();
      clock.now = minuteM + 5 * 60_000 + 10_000;
      await runner.runOnce();

      expect(slotKeys(cron.id)).toEqual([slotM]);
      expect(startSession).toHaveBeenCalledTimes(1);
    });

    it("does not lose a minute when listing schedules fails on one evaluation", async () => {
      const cron = createCron("30 12 * * *");
      const clock = { now: minuteM - 30_000 };
      const runner = cronRunner(clock);
      await runner.runOnce();

      vi.spyOn(store, "listSchedules").mockImplementationOnce(() => {
        throw new Error("database is locked");
      });
      clock.now = minuteM + 10_000;
      await runner.runOnce();
      expect(slotKeys(cron.id)).toEqual([]);

      clock.now = minuteM + 70_000;
      await runner.runOnce();
      expect(slotKeys(cron.id)).toEqual([slotM]);
    });

    it("still runs a cron minute after the clock steps back", async () => {
      const cron = createCron("30 12 * * *");
      const clock = { now: minuteM + 2 * 60_000 + 10_000 };
      const runner = cronRunner(clock);
      await runner.runOnce();
      expect(slotKeys(cron.id)).toEqual([]);

      clock.now = minuteM + 10_000;
      await runner.runOnce();
      expect(slotKeys(cron.id)).toEqual([slotM]);
    });
  });
});
