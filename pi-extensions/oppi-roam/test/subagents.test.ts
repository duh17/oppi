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
import { CHAT_INDEX_ID, listed, ours, paged } from "../phone/views.ts";
import { placesNow, sessionNow } from "../phone/places.ts";
import { type Screens, screensSocket } from "../phone/screens.ts";
import { archive, openSession, parseChatId, rename } from "../phone/session.ts";
import { sessionSocket } from "../phone/socket.ts";
import { buildListPage, buildStatePage, SUBAGENT_PACE, SUBAGENTS, subagentsView } from "../phone/subagents.ts";
import { ALLOWED, changing, checkedView, GLOBAL, heldRun, LOCAL, type Roam, roam } from "./roam.ts";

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

type Section = { readonly id: string; readonly header?: string; readonly collapsed?: boolean; readonly rows: JsonRecord[]; readonly more?: JsonRecord };
const sectionsOf = (page: JsonRecord) => page.sections as Section[];
const sectionOf = (page: JsonRecord, id: string) => sectionsOf(page).find((section) => section.id === id);

describe("oppi.subagents page layout and classification", () => {
  it("lists Needs You, Working and a folded Done, questions before failures, each subagent once with its state as a word", () => {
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

    const sections = sectionsOf(page);
    assert.deepEqual(
      sections.map(({ id, header, collapsed }) => [id, header, collapsed]),
      [
        ["needs-you", "Needs You", undefined],
        ["working", "Working", undefined],
        ["done", "Done \u00b7 2", true],
        ["archived", undefined, undefined],
      ],
    );
    const shown = (id: string) =>
      sectionOf(page, id)?.rows.map(({ kind, title, subtitle, symbol, status, since, at, link }) => ({ kind, title, subtitle, symbol, status, since, at, link }));
    const row = { kind: "item", symbol: "person", subtitle: undefined, since: undefined, at: undefined };
    // The question whole and first, then the failure with Roam's reason whole.
    assert.deepEqual(shown("needs-you"), [
      {
        ...row,
        title: "planner",
        subtitle: "Should we drop the legacy index before running the migration?",
        status: { text: "Needs you", tone: "warning" },
        since: 1_700_000_001_000,
        link: "oppi://session/sess-1.10",
      },
      {
        ...row,
        title: "migrator",
        subtitle: "Provider returned 503 Service Unavailable after 3 retries",
        status: { text: "Failed", tone: "danger" },
        link: "oppi://session/sess-1.13",
      },
    ]);
    // What each does now, and since when.
    const working = { text: "Working", tone: "accent" };
    assert.deepEqual(shown("working"), [
      { ...row, title: "builder", subtitle: "Running bash", status: working, since: 1_700_000_000_200, link: "oppi://session/sess-1.11" },
      { ...row, title: "reviewer", subtitle: "Thinking", status: working, since: 1_700_000_000_300, link: "oppi://session/sess-1.12" },
    ]);
    // Newest first, a stopped one saying so.
    assert.deepEqual(shown("done"), [
      { ...row, title: "cleaner", status: { text: "Stopped", tone: "secondary" }, at: 1_700_000_000_150, link: "oppi://session/sess-1.14" },
      { ...row, title: "helper", status: { text: "Done", tone: "success" }, at: 1_700_000_000_100, link: "oppi://session/sess-1.15" },
    ]);
    // A chat locked on the phone hides `subtitle`, `status`, `since` and `at`, never a title or a header.
    const kept = JSON.stringify(sections.map(({ header, rows }) => [header, rows.map(({ title }) => title)]));
    for (const secret of ["legacy index", "Provider returned", "Running"]) assert.ok(!kept.includes(secret), secret);

    // Archived link appears when archivedCount > 0.
    assert.equal(sectionOf(page, "archived")?.rows[0]?.push, "archived");
  });

  it("is one row under Working for one working subagent, without a step Roam doesn't name", () => {
    const page = buildListPage({ sessionId: "sess-1", active: [makeRow("21", { run: { kind: "busy" } })], archivedCount: 0, asking: new Map(), canArchive: false });
    assert.deepEqual(page.sections, [
      {
        id: "working",
        header: "Working",
        rows: [
          {
            kind: "item",
            id: "sub:21",
            title: "agent-21",
            symbol: "person",
            status: { text: "Working", tone: "accent" },
            link: "oppi://session/sess-1.21",
            home: { session: "sess-1" },
          },
        ],
      },
    ]);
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
    assert.deepEqual(sectionsOf(list).map(({ id }) => id), ["working"]);
    assert.equal(sectionOf(list, "working")?.rows.length, 9);
    assert.deepEqual(sectionOf(list, "working")?.rows[8], { kind: "item", id: "all:working", title: "Show all 65 working", push: "working" });

    // Many failures leave every shown question above them; each state is cut, counted and opened by itself.
    const failed = rows.slice(0, 20).map((row) => ({ ...row, run: { kind: "failed", reason: "model_error" } }) as SubagentRow);
    const asking = new Map(failed.slice(0, 9).map(({ conversation }) => [conversation as string, makeQuestion(conversation, "Which?")]));
    const needsYou = sectionOf(buildListPage({ sessionId: "sess-1", active: failed, archivedCount: 0, asking, canArchive: true }), "needs-you")?.rows ?? [];
    assert.deepEqual(
      needsYou.map(({ title, status, push }) => push ?? (status as JsonRecord | undefined)?.text ?? title),
      [...Array(8).fill("Needs you"), "needs", ...Array(8).fill("Failed"), "failed"],
    );
    assert.deepEqual([needsYou[8]?.title, needsYou[17]?.title], ["Show all 9 questions", "Show all 11 failed"]);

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

  it("opens Done when only done subagents exist, and nothing when there are no subagents", () => {
    const onlyDone = buildListPage({
      sessionId: "sess-1",
      active: [makeRow("1", { name: "alpha" }), makeRow("2", { name: "beta" })],
      archivedCount: 0,
      asking: new Map(),
      canArchive: true,
    });
    assert.deepEqual(
      sectionsOf(onlyDone).map(({ header, collapsed, rows }) => [header, collapsed, rows.map(({ title }) => title)]),
      [["Done \u00b7 2", false, ["alpha", "beta"]]],
    );
    assert.equal((onlyDone.summary as JsonRecord)?.subtitle, "2 done");

    const none = buildListPage({ sessionId: "sess-1", active: [], archivedCount: 0, asking: new Map(), canArchive: true });
    assert.equal(none.summary, undefined);
    assert.deepEqual(none.sections, []);
    // All archived, as a crew ends: still a way to them.
    const put = buildListPage({ sessionId: "sess-1", active: [], archivedCount: 3, asking: new Map(), canArchive: true });
    assert.equal((put.summary as JsonRecord).subtitle, "3 archived");
  });

  it("lists oppi.subagents under chat in /server/info and includes oppi.chat in capabilities", () => {
    const info = listed([checkedView(subagentsView())]);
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
    const sidebarEntry = checkedView(ours({
      id: "oppi.notes",
      title: "Notes",
      icon: "doc",
      places: ["sidebar"],
      order: 1,
      page: paged(() => async (_ctx, tell) => tell({ title: "Notes", sections: [] })),
    }));
    const chatEntry = checkedView(ours({
      id: SUBAGENTS,
      title: "Subagents",
      icon: "person.2",
      order: 0,
      places: ["chat.pill"],
      page: paged((_name, session) =>
        session === "s-ok"
          ? async (_ctx, tell) => tell({ title: "Subagents", summary: { title: "Subagents", symbol: "person.2" }, sections: [] })
          : undefined),
    }));
    const screens = {
      kinds: changing(new Map()),
      displays: changing(new Map()),
      settings: changing(false),
      webPages: () => false,
      host: { root: async (work: (ctx: never) => Promise<unknown>) => work(context as never) },
      views: Object.assign(changing(new Map([sidebarEntry, chatEntry].map((view) => [view.id, view]))), { has: async () => true, hasNow: async () => true, askedEvery: 30_000 }),
    } as unknown as Screens;

    await screensSocket(socket as never, undefined as never, context as never, screens);
    const say = (frame: JsonRecord) => socket.emit("message", JSON.stringify({ sharing: ALLOWED, ...frame }));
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

  it("tracks live Needs you, Working, Done transitions, and Archive/Restore", async () => {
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
        const asks = sectionOf(v, "needs-you")?.rows ?? [];
        const works = sectionOf(v, "working")?.rows ?? [];
        return (
          asks.length === 1 &&
          works.length === 1 &&
          asks[0]?.subtitle === "Keep the wooden fence?" &&
          works[0]?.subtitle === "Running bash" &&
          typeof works[0]?.since === "number"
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
      const viewerPage = await viewerWatch.until((v) => sectionOf(v, "working") !== undefined);
      const viewerWorkingRow = sectionOf(viewerPage, "working")?.rows[0] as JsonRecord;
      assert.equal(viewerWorkingRow.actions, undefined);
      const viewerAct = await viewerWatch.act("archive", String(viewerWorkingRow.id));
      assert.equal(viewerAct.ok, false);

      // Answer scout's question and release builder's bash run so both finish.
      await pi.as(ann, async (ctx) => {
        const cards = await cardsNow(session, ctx as Ctx);
        assert.equal(cards.length, 1);
        await answerCard(session, { id: cards[0]!.id, value: JSON.stringify({ q0: "Yes, keep it." }) }, ctx as Ctx);
      });
      held.release();

      await listWatch.until((v) => v.sections?.length === 1 && sectionOf(v, "done")?.rows.length === 2);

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
              socket.emit("message", JSON.stringify({ sharing: ALLOWED, ...frame, requestId }));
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
      assert.match(link, new RegExp(`^oppi://session/${sessionA}\\.[1-9]\\d*\\?server=${pi.fingerprint()}$`));
      const subagentId = new URL(link).pathname.slice(1);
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
