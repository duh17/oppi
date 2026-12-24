import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { after, before, describe, it, mock } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, type RequestView, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionWorkspace, type SubagentRow } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { answerCard, cardsNow } from "../inbox/asks.ts";
import { createUpload } from "../phone/files.ts";
import { isGone, keep } from "../phone/follow.ts";
import { CHAT_INDEX_ID, listed, type PhoneEntry } from "../phone/part-pages.ts";
import { placesNow, sessionNow } from "../phone/places.ts";
import { type Screens, screensSocket } from "../phone/screens.ts";
import { archive, openSession, parseChatId, rename } from "../phone/session.ts";
import { sessionSocket } from "../phone/socket.ts";
import { buildListPage, buildStatePage, SUBAGENT_PACE, SUBAGENTS, subagentsEntry } from "../phone/subagents.ts";
import { changing, GLOBAL, heldRun, LOCAL, type Roam, roam } from "./roam.ts";

const makeRow = (id: string, overrides: Partial<SubagentRow> = {}): SubagentRow => ({
  conversation: id as never,
  name: `agent-${id}`,
  model: null,
  location: null,
  run: { kind: "idle" },
  lastActivityAt: 1_700_000_000_000 as never,
  forked: false,
  ...overrides,
});

const makeQuestion = (conversation: string, question: string, raisedAt = 1_700_000_001_000): RequestView =>
  ({
    request: `req-${conversation}`,
    type: "pi.things.question",
    description: question,
    why: "",
    input: { question },
    raisedAt,
    conversation: { session: "sess-1", key: conversation },
  }) as unknown as RequestView;

describe("oppi.subagents page layout and classification", () => {
  it("counts Needs you, Working, Failed, Done in order, omits zeros, and puts each subagent in exactly one count", () => {
    const rows: SubagentRow[] = [
      // Busy subagent with an open Inbox question belongs ONLY in Needs you.
      makeRow("10", {
        name: "planner",
        run: { kind: "busy", work: { startedAt: 1_700_000_000_100 as never, rounds: 1, step: { kind: "tools", names: ["ask"] } } },
        lastActivityAt: 1_700_000_000_500 as never,
      }),
      makeRow("11", {
        name: "builder",
        run: { kind: "busy", work: { startedAt: 1_700_000_000_200 as never, rounds: 2, step: { kind: "tools", names: ["bash"] } } },
        lastActivityAt: 1_700_000_000_400 as never,
      }),
      makeRow("12", {
        name: "reviewer",
        run: { kind: "busy", work: { startedAt: 1_700_000_000_300 as never, rounds: 1, step: { kind: "thinking" } } },
        lastActivityAt: 1_700_000_000_300 as never,
      }),
      makeRow("13", {
        name: "migrator",
        run: { kind: "failed", reason: "model_error", detail: "Provider returned 503 Service Unavailable after 3 retries" },
        lastActivityAt: 1_700_000_000_200 as never,
      }),
      makeRow("14", { name: "cleaner", run: { kind: "stopped", reason: "aborted" }, lastActivityAt: 1_700_000_000_150 as never }),
      makeRow("15", { name: "helper", run: { kind: "idle" }, lastActivityAt: 1_700_000_000_100 as never }),
    ];
    const asking = new Map<string, RequestView>([
      ["10", makeQuestion("10", "Should we drop the legacy index before running the migration?")],
    ]);

    const page = buildListPage({ sessionId: "sess-1", active: rows, archivedCount: 2, asking, canArchive: true });
    const summary = page.summary as JsonRecord;
    assert.deepEqual(summary.tallies, [
      { title: "Needs you", value: 1, tone: "warning" },
      { title: "Working", value: 2, tone: "accent" },
      { title: "Failed", value: 1, tone: "danger" },
      { title: "Done", value: 2, tone: "secondary" },
    ]);

    const sections = page.sections as { id: string; rows: JsonRecord[] }[];
    const countsRow = sections[0]?.rows[0] as JsonRecord;
    assert.equal(countsRow.kind, "counts");
    assert.deepEqual(countsRow.closed, ["sub:10", "sub:11"]);
    const counts = countsRow.counts as JsonRecord[];
    assert.deepEqual(
      counts.map(({ id, title, value }) => [id, title, value]),
      [
        ["needs", "Needs you", 1],
        ["working", "Working", 2],
        ["failed", "Failed", 1],
        ["done", "Done", 2],
      ],
    );
    // Needs you: question whole, not also in Working, with link to the subagent's chat.
    const needsRows = counts[0]?.rows as JsonRecord[];
    assert.equal(needsRows.length, 1);
    assert.equal(needsRows[0]?.title, "planner");
    assert.equal(needsRows[0]?.subtitle, "Should we drop the legacy index before running the migration?");
    assert.equal(needsRows[0]?.link, "oppi://session/sess-1.10");

    // Working: current step and startedAt.
    const workingRows = counts[1]?.rows as JsonRecord[];
    assert.deepEqual(
      workingRows.map(({ title, subtitle, since, link }) => [title, subtitle, since, link]),
      [
        ["builder", "Running bash", 1_700_000_000_200, "oppi://session/sess-1.11"],
        ["reviewer", "Thinking", 1_700_000_000_300, "oppi://session/sess-1.12"],
      ],
    );

    // Failed: Roam's reason whole.
    const failedRows = counts[2]?.rows as JsonRecord[];
    assert.equal(failedRows[0]?.title, "migrator");
    assert.equal(failedRows[0]?.subtitle, "Provider returned 503 Service Unavailable after 3 retries");
    assert.equal(failedRows[0]?.link, "oppi://session/sess-1.13");

    // Done: no inline rows, always pushes its own page.
    assert.equal(counts[3]?.rows, undefined);
    assert.equal(counts[3]?.push, "done");

    // Stopped is under Done with "Stopped" on its row.
    const donePage = buildStatePage({ sessionId: "sess-1", state: "done", from: 0, rows, asking, canArchive: true });
    const doneRows = (donePage.sections as { rows: JsonRecord[] }[])[0]?.rows ?? [];
    assert.deepEqual(
      doneRows.map(({ title, status, link }) => [title, (status as JsonRecord | undefined)?.text, link]),
      [
        ["cleaner", "Stopped", "oppi://session/sess-1.14"],
        ["helper", undefined, "oppi://session/sess-1.15"],
      ],
    );

    // Archived link appears when archivedCount > 0.
    assert.equal(sections[1]?.id, "archived");
    assert.equal(sections[1]?.rows[0]?.push, "archived");
  });

  it("sets closed to Needs you rows then newest working row, or newest working alone, never failed", () => {
    const workingOnly = buildListPage({
      sessionId: "sess-1",
      active: [
        makeRow("21", { name: "older", run: { kind: "busy" }, lastActivityAt: 1_700_000_000_100 as never }),
        makeRow("22", { name: "newest", run: { kind: "busy" }, lastActivityAt: 1_700_000_000_900 as never }),
        makeRow("23", { name: "broken", run: { kind: "failed", reason: "model_error" }, lastActivityAt: 1_700_000_001_000 as never }),
      ],
      archivedCount: 0,
      asking: new Map(),
      canArchive: true,
    });
    const workingRow = (workingOnly.sections as { rows: JsonRecord[] }[])[0]?.rows[0] as JsonRecord;
    assert.deepEqual(workingRow.closed, ["sub:22"]);

    const failedOnly = buildListPage({
      sessionId: "sess-1",
      active: [
        makeRow("31", { name: "broken", run: { kind: "failed", reason: "model_error" }, lastActivityAt: 1_700_000_000_500 as never }),
        makeRow("32", { name: "finished", run: { kind: "idle" }, lastActivityAt: 1_700_000_000_400 as never }),
      ],
      archivedCount: 0,
      asking: new Map(),
      canArchive: true,
    });
    const failedRow = (failedOnly.sections as { rows: JsonRecord[] }[])[0]?.rows[0] as JsonRecord;
    assert.equal(failedRow.closed, undefined);
  });

  it("caps inline rows at 8 with Show all (push) and paginates large state pages", () => {
    const rows = Array.from({ length: 65 }, (_, i) =>
      makeRow(String(i + 1), {
        name: `worker-${i + 1}`,
        run: { kind: "busy", work: { startedAt: (1_700_000_000_000 + i) as never, rounds: 1, step: { kind: "compacting" } } },
        lastActivityAt: (1_700_000_000_000 + i) as never,
      }),
    );
    const list = buildListPage({ sessionId: "sess-1", active: rows, archivedCount: 0, asking: new Map(), canArchive: true });
    const counts = ((list.sections as { rows: JsonRecord[] }[])[0]?.rows[0]?.counts ?? []) as JsonRecord[];
    // Zero counts are omitted: only Working is present.
    assert.deepEqual(counts.map(({ id }) => id), ["working"]);
    assert.equal((counts[0]?.rows as JsonRecord[]).length, 8);
    assert.equal(counts[0]?.value, 65);
    assert.equal(counts[0]?.push, "working");

    const first = buildStatePage({ sessionId: "sess-1", state: "working", from: 0, rows, asking: new Map(), canArchive: true });
    const firstSection = (first.sections as { rows: JsonRecord[]; more?: JsonRecord }[])[0];
    assert.equal(firstSection?.rows.length, 50);
    assert.equal(firstSection?.rows[0]?.subtitle, "Compacting");
    assert.equal(firstSection?.more?.page, "working/50");

    const second = buildStatePage({ sessionId: "sess-1", state: "working", from: 50, rows, asking: new Map(), canArchive: true });
    const secondSection = (second.sections as { rows: JsonRecord[]; more?: JsonRecord }[])[0];
    assert.equal(secondSection?.rows.length, 15);
    assert.equal(secondSection?.more, undefined);
  });

  it("shows a quiet line when only done subagents exist, and nothing when there are no subagents", () => {
    const onlyDone = buildListPage({
      sessionId: "sess-1",
      active: [makeRow("1", { name: "alpha" }), makeRow("2", { name: "beta" })],
      archivedCount: 0,
      asking: new Map(),
      canArchive: true,
    });
    const rows = (onlyDone.sections as { rows: JsonRecord[] }[])[0]?.rows ?? [];
    assert.equal(rows.length, 1);
    assert.equal(rows[0]?.kind, "item");
    assert.equal(rows[0]?.title, "2 subagents done");
    assert.equal(rows[0]?.push, "done");
    assert.equal((onlyDone.summary as JsonRecord)?.subtitle, "2 done");

    const none = buildListPage({ sessionId: "sess-1", active: [], archivedCount: 0, asking: new Map(), canArchive: true });
    assert.equal(none.summary, undefined);
    assert.deepEqual(none.sections, []);
    // All archived, as a crew ends: still a way to them.
    const put = buildListPage({ sessionId: "sess-1", active: [], archivedCount: 3, asking: new Map(), canArchive: true });
    assert.equal((put.summary as JsonRecord).subtitle, "3 archived");
  });

  it("lists oppi.subagents under chat in /server/info and includes oppi.chat in capabilities", () => {
    const entry = subagentsEntry();
    const info = listed([entry], context as Ctx);
    assert.deepEqual(info.sidebar, []);
    assert.deepEqual(info.chat, [
      {
        id: SUBAGENTS,
        title: "Subagents",
        icon: "person.2",
        order: 0,
        scopes: ["session"],
        at: "chat",
        opens: "drawer",
        size: "regular",
        inLists: true,
      },
    ]);
    assert.deepEqual(info.capability, { screens: { v: 1, entries: [CHAT_INDEX_ID, SUBAGENTS] } });
  });

  it("sends at most once per second while changes burst and always delivers the final state", async () => {
    mock.timers.enable({ apis: ["setTimeout", "Date"], now: 1_000_000 });
    const controller = new AbortController();
    try {
      const source = changing(0);
      const sent: { readonly at: number; readonly value: number }[] = [];
      const flush = async (ms: number) => {
        for (let elapsed = 0; elapsed < ms; elapsed += 50) {
          mock.timers.tick(50);
          for (let turn = 0; turn < 5; turn += 1) await new Promise((resolve) => setImmediate(resolve));
        }
      };
      const running = keep(
        [source],
        { ...context, abortSignal: controller.signal } as Ctx,
        () => ({ count: source.value }),
        (frame) => sent.push({ at: Date.now(), value: Number(frame.count) }),
        SUBAGENT_PACE,
      ).catch(() => {});

      await flush(50);
      // 300 rapid updates over 2.4 seconds (every 50ms in bursts).
      for (let i = 1; i <= 48; i += 1) {
        for (let burst = 0; burst < 6; burst += 1) source.set(i * 10 + burst);
        await flush(50);
      }
      source.set(999);
      await flush(1_500);

      assert.ok(sent.length >= 2 && sent.length <= 5, `expected <= 5 frames, got ${sent.length}: ${JSON.stringify(sent)}`);
      for (let i = 1; i < sent.length; i += 1) {
        assert.ok(
          sent[i]!.at - sent[i - 1]!.at >= 1000,
          `frames ${i - 1} and ${i} arrived ${sent[i]!.at - sent[i - 1]!.at}ms apart`,
        );
      }
      assert.equal(sent.at(-1)?.value, 999);
      controller.abort();
      source.fail(new Error("stop"));
      await running;
    } finally {
      controller.abort();
      mock.timers.reset();
    }
  });

  it("enforces server vs session:<id> scopes in screensSocket", async () => {
    const frames: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), {
      OPEN: 1,
      readyState: 1,
      bufferedAmount: 0,
      terminate: mock.fn(),
      send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord),
    });
    const sidebarEntry: PhoneEntry = {
      id: "oppi.notes",
      title: "Notes",
      icon: "doc",
      order: 1,
      page: () => async (_ctx, tell) => tell({ title: "Notes", sections: [] }),
    };
    const chatEntry: PhoneEntry = {
      id: SUBAGENTS,
      title: "Subagents",
      icon: "person.2",
      order: 0,
      at: "chat",
      page: (_name, session) =>
        session === "s-ok"
          ? async (_ctx, tell) => tell({ title: "Subagents", summary: { title: "Subagents", symbol: "person.2" }, sections: [] })
          : undefined,
    };
    const screens = {
      kinds: changing(new Map()),
      displays: changing(new Map()),
      settings: changing(false),
      webPages: () => false,
      host: { root: async (work: (ctx: never) => Promise<unknown>) => work(context as never) },
      entries: () => [sidebarEntry, chatEntry],
    } as unknown as Screens;

    await screensSocket(socket as never, undefined as never, context as never, screens);
    const say = (frame: JsonRecord) => socket.emit("message", JSON.stringify(frame));
    say({ type: "watch", watch: "w-chat-on-server", entry: SUBAGENTS, scope: "server", page: "list", v: 1 });
    say({ type: "watch", watch: "w-index-on-server", entry: CHAT_INDEX_ID, scope: "server", page: "list", v: 1 });
    say({ type: "watch", watch: "w-sidebar-on-session", entry: "oppi.notes", scope: "session:s-ok", page: "list", v: 1 });
    say({ type: "watch", watch: "w-places-on-session", entry: "oppi.places", scope: "session:s-ok", page: "tree", v: 1 });
    say({ type: "watch", watch: "w-chat-unknown-session", entry: SUBAGENTS, scope: "session:s-missing", page: "list", v: 1 });
    say({ type: "watch", watch: "w-index-ok", entry: CHAT_INDEX_ID, scope: "session:s-ok", page: "list", v: 1 });
    await new Promise((resolve) => setTimeout(resolve, 50));

    const byWatch = (w: string) => frames.find((f) => f.watch === w);
    assert.deepEqual(byWatch("w-chat-on-server"), { type: "ended", watch: "w-chat-on-server", reason: "unsupported" });
    assert.deepEqual(byWatch("w-index-on-server"), { type: "ended", watch: "w-index-on-server", reason: "unsupported" });
    assert.deepEqual(byWatch("w-sidebar-on-session"), { type: "ended", watch: "w-sidebar-on-session", reason: "unsupported" });
    assert.deepEqual(byWatch("w-places-on-session"), { type: "ended", watch: "w-places-on-session", reason: "unsupported" });
    assert.deepEqual(byWatch("w-chat-unknown-session"), { type: "ended", watch: "w-chat-unknown-session", reason: "gone" });
    const indexVal = byWatch("w-index-ok")?.value as JsonRecord;
    const rows = (indexVal.sections as { rows: JsonRecord[] }[])[0]?.rows ?? [];
    assert.equal(rows.length, 1);
    assert.equal(rows[0]?.id, SUBAGENTS);
    assert.equal(rows[0]?.link, "oppi://panel?session=s-ok&id=oppi.subagents");
    socket.emit("close");
  });
});

describe("oppi.subagents in Pi Roam", () => {
  let pi: Roam;
  let ann: PagePerson;
  let eve: PagePerson;
  let viewer: PagePerson;
  let shop: string;
  let barn: string;
  let models = 0;

  const makePlace = async (name: string, inside = GLOBAL, kind: string = Project.name, input: object = { folder: pi.server.home }) =>
    (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace;

  const makeProvider = async (...script: string[]) => {
    const [global] = (await pi.as(ann, placesNow)).keys();
    return testModelProvider(pi.server, { workspace: global as never, by: ann as never, script, name: `SubFaux ${(models += 1)}` }, context);
  };

  const say = async (session: string, words: string) =>
    pi.as(ann, async (ctx) => {
      await withTicks((await openSession(ctx as Ctx, session)).feed, "send")?.submit(
        { parts: [words], whenBusy: "followUp", requestId: `${session}-${words}-${Date.now()}` as never },
        ctx,
      );
    });

  const spawnCall = (name: string, task: string, model: { provider: string; model: string; thinking: string }) =>
    callAnswer("codemode", {
      code: `return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name, task, model })})`,
    });

  const askCall = (question: string) =>
    callAnswer("codemode", {
      code: `return await tools.pi__things__workspace__ask(${JSON.stringify({ question })})`,
    });

  before(async () => {
    pi = await roam(TEST_MODEL_PROVIDER);
    ann = await owner(pi.server, context);
    shop = await makePlace("Workshop");
    barn = await makePlace("Barn");
    eve = await person(pi.server, { name: "Eve", in: [barn as never], role: "participant" }, context);
    viewer = await person(pi.server, { name: "Sam", in: [shop as never], role: "viewer" }, context);
  });

  after(async () => {
    await pi.close();
    assert.deepEqual(pi.errors(), []);
  });

  it("ends unknown, non-session, and unreadable sessions as gone", async () => {
    const mainProvider = await makeProvider("Hello.");
    const session = await makePlace("Secret bench", shop, SessionWorkspace.name, {
      model: { provider: mainProvider, model: "faux-1", thinking: "off" },
    });
    const annPhone = await pi.phone(ann);
    const evePhone = await pi.phone(eve);

    const unknown = annPhone.watch(SUBAGENTS, "list", [], "session:no-such-session");
    await unknown.until((_v, frame) => frame.type === "ended" && frame.reason === "gone");

    const project = annPhone.watch(SUBAGENTS, "list", [], `session:${shop}`);
    await project.until((_v, frame) => frame.type === "ended" && frame.reason === "gone");

    const unreadable = evePhone.watch(SUBAGENTS, "list", [], `session:${session}`);
    await unreadable.until((_v, frame) => frame.type === "ended" && frame.reason === "gone");

    const unreadableIndex = evePhone.watch(CHAT_INDEX_ID, "list", [], `session:${session}`);
    await unreadableIndex.until((_v, frame) => frame.type === "ended" && frame.reason === "gone");
  });

  it("tracks live Needs you, Working, Done transitions, quiet done line, and Archive/Restore", async () => {
    const held = heldRun();
    try {
      const scoutProvider = await makeProvider(askCall("Keep the wooden fence?"), "Fence kept.");
      const builderProvider = await makeProvider(held.call, "Built it.");
      const mainProvider = await makeProvider(
        spawnCall("scout", "Ask about the fence.", { provider: scoutProvider, model: "faux-1", thinking: "off" }),
        spawnCall("builder", "Run the build.", { provider: builderProvider, model: "faux-1", thinking: "off" }),
        "Spawned both.",
      );

      const session = await makePlace("Renovation", shop, SessionWorkspace.name, {
        model: { provider: mainProvider, model: "faux-1", thinking: "off" },
      });

      const annPhone = await pi.phone(ann);
      const viewerPhone = await pi.phone(viewer);
      const scope = `session:${session}`;

      // Before any subagents: nothing in oppi.chat and empty sections in oppi.subagents.
      const indexWatch = annPhone.watch(CHAT_INDEX_ID, "list", [], scope);
      const listWatch = annPhone.watch(SUBAGENTS, "list", [], scope);
      await indexWatch.until((v) => Array.isArray(v.sections) && v.sections[0]?.rows?.length === 0);
      await listWatch.until((v) => Array.isArray(v.sections) && v.sections.length === 0 && v.summary === undefined);

      // Kick off the main session so it spawns both subagents.
      await say(session, "Start the crew.");

      // Wait until scout is in Needs you (with full question) and builder is in Working (Running bash + since).
      const activePage = await listWatch.until((v) => {
        const counts = v.sections?.[0]?.rows?.[0]?.counts as JsonRecord[] | undefined;
        if (!counts) return false;
        const needs = counts.find((c) => c.id === "needs");
        const working = counts.find((c) => c.id === "working");
        const workingRow = (working?.rows as JsonRecord[] | undefined)?.[0];
        return (
          needs?.value === 1 &&
          working?.value === 1 &&
          (needs?.rows as JsonRecord[] | undefined)?.[0]?.subtitle === "Keep the wooden fence?" &&
          workingRow?.subtitle === "Running bash" &&
          typeof workingRow?.since === "number"
        );
      });
      assert.deepEqual(
        (activePage.summary as JsonRecord).tallies,
        [
          { title: "Needs you", value: 1, tone: "warning" },
          { title: "Working", value: 1, tone: "accent" },
        ],
      );

      // Chat index carries the same tallies and panel link.
      await indexWatch.until((v) => {
        const row = v.sections?.[0]?.rows?.[0];
        return row?.id === SUBAGENTS && Array.isArray(row.tallies) && row.tallies.length === 2;
      });

      // Viewer can read the page, gets no Archive action, and is refused if trying to archive.
      const viewerWatch = viewerPhone.watch(SUBAGENTS, "list", [], scope);
      const viewerPage = await viewerWatch.until((v) => v.sections?.[0]?.rows?.[0]?.kind === "counts");
      const viewerWorkingCount = (viewerPage.sections[0].rows[0].counts as JsonRecord[]).find((c) => c.id === "working");
      const viewerWorkingRow = (viewerWorkingCount?.rows as JsonRecord[] | undefined)?.[0] as JsonRecord;
      assert.equal(viewerWorkingRow.actions, undefined);
      const viewerAct = await viewerWatch.act("archive", String(viewerWorkingRow.id));
      assert.equal(viewerAct.ok, false);

      // Answer scout's question and release builder's bash run so both finish -> quiet done line.
      await pi.as(ann, async (ctx) => {
        const cards = await cardsNow(session, ctx as Ctx);
        assert.equal(cards.length, 1);
        await answerCard(session, { id: cards[0]!.id, value: JSON.stringify({ q0: "Yes, keep it." }) }, ctx as Ctx);
      });
      held.release();

      const quietPage = await listWatch.until((v) => {
        const row = v.sections?.[0]?.rows?.[0];
        return row?.kind === "item" && row?.id === "done" && row?.title === "2 subagents done";
      });
      assert.equal(quietPage.sections[0].rows[0].push, "done");

      // Push the Done page, archive one subagent, then restore it from the Archived page.
      const doneWatch = annPhone.watch(SUBAGENTS, "done", [], scope);
      const donePage = await doneWatch.until((v) => v.sections?.[0]?.rows?.length === 2);
      const scoutRow = (donePage.sections[0].rows as JsonRecord[]).find((r) => r.title === "scout");
      assert.ok(scoutRow);
      const archivedResult = await doneWatch.act("archive", String(scoutRow.id));
      assert.equal(archivedResult.ok, true);

      await doneWatch.until((v) => v.sections?.[0]?.rows?.length === 1);
      await listWatch.until((v) => v.sections?.some((s: JsonRecord) => s.id === "archived"));

      const archivedWatch = annPhone.watch(SUBAGENTS, "archived", [], scope);
      const archivedPage = await archivedWatch.until((v) => v.sections?.[0]?.rows?.length === 1);
      const archivedScout = archivedPage.sections[0].rows[0] as JsonRecord;
      assert.equal(archivedScout.title, "scout");
      const restoredResult = await archivedWatch.act("restore", String(archivedScout.id));
      assert.equal(restoredResult.ok, true);

      await archivedWatch.until((v) => v.state?.kind === "empty");
      await doneWatch.until((v) => v.sections?.[0]?.rows?.length === 2);
    } finally {
      held.release();
    }
  });

  it("opens, reads, prompts, stops, refuses rename, and archives only the subagent — enforcing parent access and rejecting bad ids", async () => {
    const asServer = (<T>(work: (root: Ctx) => Promise<T>) => pi.server.host.root(work, context)) as never;
    const chatting = (
      who: PagePerson,
      chatId: string,
      use: (chat: {
        frames: JsonRecord[];
        ask(frame: JsonRecord): Promise<JsonRecord>;
        until(is: (frame: JsonRecord) => unknown): Promise<JsonRecord>;
      }) => Promise<void>,
    ) =>
      pi.as(who, async (ctx) => {
        const frames: JsonRecord[] = [];
        const socket = Object.assign(new EventEmitter(), {
          OPEN: 1,
          readyState: 1,
          bufferedAmount: 0,
          send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord),
        });
        const next = async (is: (frame: JsonRecord) => unknown) => {
          for (const end = Date.now() + 20_000; ; ) {
            const found = frames.find(is);
            if (found) return found;
            if (Date.now() > end) throw new Error(`Never came: ${JSON.stringify(frames).slice(-1500)}`);
            await new Promise((resolve) => setTimeout(resolve, 20));
          }
        };
        let asked = 0;
        await sessionSocket(socket as never, { params: { session: chatId } } as never, ctx as Ctx, "epoch", asServer, LOCAL);
        try {
          await use({
            frames,
            until: next,
            ask: (frame) => {
              const requestId = `r${(asked += 1)}`;
              socket.emit("message", JSON.stringify({ ...frame, requestId }));
              return next((each) => each.type === "command_result" && each.requestId === requestId);
            },
          });
        } finally {
          socket.readyState = 3;
          socket.emit("close");
        }
      });

    const held = heldRun();
    try {
      const workerProvider = await makeProvider("First subagent report.", held.call, "Follow-up received.");
      const mainProvider = await makeProvider(
        spawnCall("carpenter", "Build the shelf.", { provider: workerProvider, model: "faux-1", thinking: "off" }),
        "Main finished.",
      );
      const otherProvider = await makeProvider("Other session.");

      const sessionA = await makePlace("Woodshop", shop, SessionWorkspace.name, {
        model: { provider: mainProvider, model: "faux-1", thinking: "off" },
      });
      const sessionB = await makePlace("Barn bench", barn, SessionWorkspace.name, {
        model: { provider: otherProvider, model: "faux-1", thinking: "off" },
      });

      await say(sessionA, "Start carpenter.");

      // Find the subagent's link from the Done page once carpenter finishes its first reply.
      const annPhone = await pi.phone(ann);
      const doneWatch = annPhone.watch(SUBAGENTS, "done", [], `session:${sessionA}`);
      const donePage = await doneWatch.until((v) =>
        (v.sections?.[0]?.rows as JsonRecord[] | undefined)?.some((r) => r.title === "carpenter"),
      );
      const carpenterRow = (donePage.sections[0].rows as JsonRecord[]).find((r) => r.title === "carpenter")!;
      const link = String(carpenterRow.link);
      assert.match(link, new RegExp(`^oppi://session/${sessionA}\\.[1-9]\\d*$`));
      const subagentId = decodeURIComponent(link.slice("oppi://session/".length));
      const conversationKey = subagentId.split(".")[1]!;

      // Watching oppi.subagents on a subagent id ends as gone (one level only).
      const nestedWatch = annPhone.watch(SUBAGENTS, "list", [], `session:${subagentId}`);
      await nestedWatch.until((_v, frame) => frame.type === "ended" && frame.reason === "gone");

      // sessionNow returns the subagent's own metadata, naming its parent session.
      const summary = await pi.as(ann, (ctx) => sessionNow(ctx as Ctx, subagentId));
      assert.deepEqual(
        [summary.id, summary.name, summary.workspaceId, summary.parentSessionId],
        [subagentId, "carpenter", shop, sessionA],
      );

      // Open the subagent's chat: read its transcript, send a message, stop a busy turn, and refuse rename.
      await chatting(ann, subagentId, async (chat) => {
        const connected = await chat.until((f) => f.type === "connected");
        assert.equal((connected.session as JsonRecord)?.id, subagentId);
        assert.equal((connected.session as JsonRecord)?.name, "carpenter");
        assert.equal((connected.session as JsonRecord)?.parentSessionId, sessionA);

        await chat.ask({ type: "attach" });
        const snap = await chat.until((f) => f.type === "snapshot");
        assert.equal(snap.conversationId, Number(conversationKey));
        assert.match(JSON.stringify(snap.entries), /First subagent report/);
        assert.doesNotMatch(JSON.stringify(snap.entries), /Main finished/);

        // Rename is refused in plain words, leaving parent and subagent names intact.
        const renamed = await chat.ask({ type: "set_session_name", name: "Joiner" });
        assert.equal(renamed.success, false);
        assert.match(String(renamed.error), /Subagents can't be renamed/);

        // Send a message that starts the held bash run, then stop it.
        assert.equal((await chat.ask({ type: "prompt", message: "Run the long cut.", clientTurnId: "sub-1" })).success, true);
        await chat.until((f) => f.type === "state" && (f.session as JsonRecord)?.status === "busy");
        // Roam 1.11.0 can answer a Stop as a run begins, and start its command all the same: stop the command itself.
        await held.started();
        assert.equal((await chat.ask({ type: "stop" })).success, true);
        await chat.until((f) => f.type === "stop_confirmed");
        await chat.until((f) => f.type === "state" && (f.session as JsonRecord)?.status === "ready");

        // Send another message after stop and verify the subagent answers.
        assert.equal((await chat.ask({ type: "prompt", message: "Confirm ready.", clientTurnId: "sub-2" })).success, true);
        await chat.until(
          (f) =>
            (f.type === "update" || f.type === "snapshot") &&
            JSON.stringify(f.entries ?? []).includes("Follow-up received."),
        );
      });

      // Rename helper also refuses directly, and parent session still has its original name.
      await assert.rejects(pi.as(ann, (ctx) => rename(ctx as Ctx, subagentId, "Joiner")), /Subagents can't be renamed/);
      assert.equal((await pi.as(ann, (ctx) => sessionNow(ctx as Ctx, sessionA))).name, "Woodshop");

      // Viewer inherits parent read access, and cannot send, stop, or archive the subagent.
      await chatting(viewer, subagentId, async (chat) => {
        await chat.ask({ type: "attach" });
        const snap = await chat.until((f) => f.type === "snapshot");
        assert.match(JSON.stringify(snap.entries), /First subagent report/);
        const sent = await chat.ask({ type: "prompt", message: "Sneak in", clientTurnId: "v-1" });
        assert.equal(sent.success, false);
        assert.match(String(sent.error), /role/i);
        const stopped = await chat.ask({ type: "stop" });
        assert.equal(stopped.success, false);
        assert.match(String(stopped.error), /role/i);
      });
      await assert.rejects(pi.as(viewer, (ctx) => archive(ctx as Ctx, subagentId)), /role/i);

      // Malformed ids and cross-session / main-conversation / unreadable-session ids are rejected everywhere.
      const malformed = ["", ".", ".2", `${sessionA}.`, `${sessionA}.0`, `${sessionA}.-1`, `${sessionA}.abc`, `${sessionA}.01`, `${sessionA}.2.3`];
      for (const bad of malformed) {
        assert.throws(() => parseChatId(bad), (error) => isGone(error));
        await assert.rejects(pi.as(ann, (ctx) => openSession(ctx as Ctx, bad)), (error) => isGone(error));
        await assert.rejects(pi.as(ann, (ctx) => sessionNow(ctx as Ctx, bad)), (error) => isGone(error));
        await assert.rejects(pi.as(ann, (ctx) => archive(ctx as Ctx, bad)), (error) => isGone(error));
        await assert.rejects(pi.as(ann, (ctx) => createUpload(bad, { name: "a.txt", sizeBytes: 1 }, ctx as Ctx)), (error) => isGone(error));
      }

      // Main conversation key ("1") cannot be opened as a subagent id.
      await assert.rejects(pi.as(ann, (ctx) => openSession(ctx as Ctx, `${sessionA}.1`)), (error) => isGone(error));

      // Conversation key belonging to sessionA cannot be reached through sessionB (nor by Eve, who can read sessionB).
      const crossSession = `${sessionB}.${conversationKey}`;
      for (const who of [ann, eve]) {
        await assert.rejects(pi.as(who, (ctx) => openSession(ctx as Ctx, crossSession)), (error) => isGone(error));
        await assert.rejects(pi.as(who, (ctx) => sessionNow(ctx as Ctx, crossSession)), (error) => isGone(error));
        await assert.rejects(pi.as(who, (ctx) => archive(ctx as Ctx, crossSession)), (error) => isGone(error));
        await assert.rejects(
          pi.as(who, (ctx) => createUpload(crossSession, { name: "a.txt", sizeBytes: 1 }, ctx as Ctx)),
          (error) => isGone(error),
        );
      }

      // Eve (no access to Workshop / sessionA) cannot reach sessionA's subagent by its real id.
      await assert.rejects(pi.as(eve, (ctx) => openSession(ctx as Ctx, subagentId)), (error) => isGone(error));
      await assert.rejects(pi.as(eve, (ctx) => sessionNow(ctx as Ctx, subagentId)), (error) => isGone(error));
      await assert.rejects(pi.as(eve, (ctx) => archive(ctx as Ctx, subagentId)), (error) => isGone(error));
      await assert.rejects(
        pi.as(eve, (ctx) => createUpload(subagentId, { name: "a.txt", sizeBytes: 1 }, ctx as Ctx)),
        (error) => isGone(error),
      );
      assert.deepEqual(await pi.as(eve, (ctx) => cardsNow(subagentId, ctx as Ctx)), []);

      // DELETE (`archive`) archives ONLY the subagent, NEVER its parent session.
      await pi.as(ann, (ctx) => archive(ctx as Ctx, subagentId));
      const archivedWatch = annPhone.watch(SUBAGENTS, "archived", [], `session:${sessionA}`);
      await archivedWatch.until((v) =>
        (v.sections?.[0]?.rows as JsonRecord[] | undefined)?.some((r) => r.title === "carpenter"),
      );
      // Parent session is still live and readable.
      const parentAfter = await pi.as(ann, (ctx) => sessionNow(ctx as Ctx, sessionA));
      assert.equal(parentAfter.name, "Woodshop");
    } finally {
      held.release();
    }
  });
});
