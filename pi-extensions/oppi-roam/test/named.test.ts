import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync, truncateSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { BACKGROUND_CONTEXT as context, type Ctx, until as untilValue, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { Files } from "@earendil-works/pi-roam/v1/files";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { currentFile, currentFileMediaInfo, currentFileSidecars, resolveSessionRoot } from "../phone/browse.ts";
import { codeSpans, NAMED_MAX, namedPath, namesPath, NO_ANSWER, NOT_NAMED, placedPath, readNamed, Said, writtenPath } from "../phone/named.ts";
import { placesNow } from "../phone/places.ts";
import { openSession } from "../phone/session.ts";
import { saveText } from "../phone/write.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

/** Pi Roam's own source `path`, which its page runs. */
const ofRoam = (path: string) => {
  const api = fileURLToPath(import.meta.resolve("@earendil-works/pi-roam/v1"));
  return import(`${api.slice(0, api.indexOf("/@earendil-works/pi-roam/") + "/@earendil-works/pi-roam/".length)}plugins/${path}`);
};

/** What a code span is as a path, by the app and by Pi Roam's page: one table for both. */
const { cases, messages } = JSON.parse(readFileSync(new URL("../../../protocol/path-mentions.json", import.meta.url), "utf8")) as { cases: { written: string; path: string | null }[]; messages: { text: string; paths: string[] }[] };
it("reads a code span as a path exactly when Pi Roam's page does", async () => {
  const { pathOf } = (await ofRoam("transcript/answer-mentions.ts")) as { pathOf: (written: string) => string | undefined };
  assert.deepEqual(cases.map(({ written }) => [written, pathOf(written) ?? null]), cases.map(({ written, path }) => [written, path]));
});

it("finds in a message the paths the app makes links of", async () => {
  const { pathOf } = (await ofRoam("transcript/answer-mentions.ts")) as { pathOf: (written: string) => string | undefined };
  for (const { text, paths } of messages) {
    // What it reads of a span is the path the page and the app read of it.
    const read = codeSpans(text).flatMap((code) => (pathOf(code) === undefined ? [] : [writtenPath(code)]));
    assert.deepEqual(read, paths, text);
    for (const path of paths) assert.ok(namesPath(text, placedPath("/home/ann", "/work", path)!, (written) => placedPath("/home/ann", "/work", written)), text);
  }
});

/** What this thread itself has worked, in ms: a clock would count what else the computer does. */
const worked = () => {
  const { user, system } = process.threadCpuUsage();
  return (user + system) / 1000;
};

it("finds a path named in backticks alone, whatever its line, and parses no message that takes long", () => {
  const place = (written: string) => placedPath("/home/ann", "/work", written);
  for (const text of ["See `/etc/hosts`.", "`/etc/hosts:3`", "`` /etc/hosts ``", "`a` b `/etc/../etc/hosts#L2-L4`", "`../etc/hosts`"]) assert.ok(namesPath(text, "/etc/hosts", place), text);
  for (const text of ["/etc/hosts", "`/etc/hosts.bak`", "`cat /etc/hosts`", "[x](/etc/hosts)", "`~ann/etc/hosts`"]) assert.ok(!namesPath(text, "/etc/hosts", place), text);
  assert.ok(namesPath("`~/x.md`", "/home/ann/x.md", place));
  // Texts Marked takes long over, or fails at: all of Pi Roam would wait.
  for (const hostile of ["a*b_", "_a*b~", "- a\n", "` ", "`a", "[", "*a **b ", "![[", "> ", "- ", "<a ", "\\`"])
    for (const size of [16 * 1024, 24 * 1024, 200 * 1024, 5 * 1024 * 1024]) {
      const text = `${hostile.repeat(size / hostile.length - 10)} \`/etc/hosts\``.slice(-size);
      const start = worked();
      namesPath(text, "/etc/hosts", place);
      const took = worked() - start;
      // The longest one parsed takes the worst of these a third of a second; a longer one isn't parsed.
      assert.ok(took < (size > 16 * 1024 ? 150 : 2000), `${JSON.stringify(hostile)} × ${size}: ${took} ms`);
    }
  // Too long to look into, and far too deep: not named, instead of an error.
  assert.ok(namesPath(`${"word ".repeat(3000)}\`/etc/hosts\``, "/etc/hosts", place));
  assert.ok(!namesPath(`${"word ".repeat(3400)}\`/etc/hosts\``, "/etc/hosts", place));
});

it("looks into one message at a time, however many ask, with a turn for everybody else between, and stops once nobody waits", async () => {
  const text = `${"a*b_".repeat(4000)} hosts \``;
  let pages = 0;
  const read = async () => {
    pages += 1;
    if (pages > 20) throw new Error("It goes on though nobody waits.");
    return { items: Array.from({ length: 50 }, (_, at) => ({ id: 5000 - pages * 100 - at, kind: "pi.assistant", model: [{ role: "assistant", content: [{ type: "text", text }] }] })), more: true };
  };
  let [last, longest] = [worked(), 0];
  const turn = () => {
    longest = Math.max(longest, worked() - last);
    last = worked();
  };
  const turns = setInterval(turn, 1);
  // Each has a page that takes far longer than anybody waits.
  const asked = Array.from({ length: 20 }, () => new Said().names(read, "/etc/hosts", (written) => written, 1500));
  const said = await Promise.all(asked).finally(() => clearInterval(turns));
  turn();
  assert.deepEqual(new Set(said), new Set([false]));
  // One of these takes a twentieth of a second, and twenty at once a second.
  assert.ok(longest < 500, `the most done without a turn for others: ${longest} ms`);
});

it("reads a chat once for however many files, and what came since", async () => {
  const say = (id: number, text: string) => ({ id, kind: "pi.assistant", model: [{ role: "assistant", content: [{ type: "text", text }] }] });
  const entries = Array.from({ length: 5000 }, (_, at) => say(at + 1, `Step ${at + 1}: \`/tmp/${at + 1}.png\`.`));
  let reads = 0;
  const read = async ({ order, limit, ...bounds }: { order: string; limit: number; minEntry?: number; maxEntry?: number }) => {
    reads += 1;
    const { minEntry = 0, maxEntry = Infinity } = bounds;
    const all = entries.filter(({ id }) => id >= minEntry && id <= maxEntry);
    if (order === "descending") all.reverse();
    return { items: all.slice(0, limit), more: all.length > limit };
  };
  const said = new Said();
  const names = (path: string) => said.names(read as never, path, (written) => written, 20_000);
  // The first is among the newest: no more is read for it.
  assert.deepEqual([await names("/tmp/4990.png"), reads], [true, 1]);
  const all = await Promise.all(Array.from({ length: 100 }, (_, at) => names(`/tmp/none-${at}.png`)));
  assert.deepEqual(new Set(all), new Set([false]));
  // The 2,000 newest once, and for each whether something came.
  assert.ok(reads <= 1 + 19 + 100, String(reads));
  assert.deepEqual([await names("/tmp/3001.png"), await names("/tmp/3000.png")], [true, false]);
  entries.push(say(5001, "Now `/tmp/none-7.png`."));
  assert.equal(await names("/tmp/none-7.png"), true);
  // One phone's read that fails is not the next one's.
  await assert.rejects(new Promise((resolve, reject) => void said.names(async () => Promise.reject(new Error("left")), "/tmp/x.png", (written) => written, 1000).then(resolve, reject)), /left/);
  assert.equal(await names("/tmp/4000.png"), true);
});

describe("a path tapped on the phone", () => {
  let pi: Roam;
  let ann: PagePerson;
  let bob: PagePerson;
  let mallory: PagePerson;
  let dir: string;
  let projectId: string;
  let chat: string;
  let moved: string;
  let global: string;
  let models = 0;
  /** Other names macOS has for a file with a login in the home folder. */
  let aliases: string[] = [];

  const request = (path: string, query: Record<string, string>, headers: Record<string, string> = {}, method = "GET") =>
    ({ method, path, params: {}, query: new URLSearchParams(query), headers: new Headers(headers), json: async () => undefined, body: () => (async function* () {})() }) as unknown as HttpRequest;
  const local = () => ({ home: pi.server.home, dataDir: pi.server.dataDir, stateDir: pi.server.dataDir });
  const tap = (path: string, sessionId: string | undefined = chat, who = ann) =>
    pi.as(who, async (ctx) => {
      const { status = 200, value } = (await namedPath(request("", { path, ...(sessionId ? { sessionId } : {}) }), ctx as Ctx, projectId as never, local())) as unknown as { status?: number; value: JsonRecord };
      return status === 200 ? value : { status, ...value };
    });
  const read = (path: string, sessionId = chat, who = ann, method = "GET") =>
    pi.as(who, async (ctx) => {
      const asked = () => request("", { origin: "session", sessionId, path }, {}, method);
      const answer = ((await readNamed(asked(), pi.server.port, ctx as Ctx, local())) ?? (await currentFile(asked(), pi.server.port, ctx as Ctx, local()))) as HttpResponse & { status?: number; value?: JsonRecord };
      if (answer.kind !== "bytes") return `${answer.status} ${answer.value?.error}`;
      return answer.size ? Buffer.from(await answer.read(0, answer.size, ctx as Ctx)).toString() : "";
    });
  const file = (path: string, origin = "session") => ({ matches: [{ origin, path, kind: "file" }] });
  const folder = (path: string, origin = "session") => ({ matches: [{ origin, path, kind: "directory" }] });
  const OUTSIDE = { matches: [], outside: true };

  const signedIn = async (who: PagePerson, subject: string) =>
    ({
      ...who,
      signIn: await pi.as(ann, async (ctx) => (await (await ctx.get(SignIns, {})).issue({ person: who.person, name: who.name, provider: "oppi.mobile", subject, label: subject, kind: "device" }, ctx)).signIn),
    }) as PagePerson;
  /** A chat in the project whose agent answers `answer`. */
  const chatWith = async (answer: string, words = "Which files?") => {
    const provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script: [answer], name: `Faux ${(models += 1)}` }, context);
    const { workspace } = await pi.at(ann, projectId, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Files", input: { model: { provider, model: "faux-1", thinking: "off" } } }, ctx));
    await pi.as(ann, async (ctx) => void (await withTicks((await openSession(ctx as Ctx, workspace)).feed, "send")?.submit({ parts: [words], whenBusy: "followUp", requestId: `${workspace}1` as never }, ctx)));
    for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
      const entries = await pi.as(ann, async (ctx) => (await withTicks((await openSession(ctx as Ctx, workspace)).feed, "read")!.entries({ order: "descending", limit: 20 }, ctx)).items);
      if (JSON.stringify(entries).includes(JSON.stringify(answer).slice(1, -1))) break;
      if (Date.now() > end) throw new Error("No answer came.");
    }
    return workspace;
  };

  before(async () => {
    pi = await roam(TEST_MODEL_PROVIDER);
    ann = await owner(pi.server, context);
    ann = await signedIn(ann, "ann-phone");
    global = [...(await pi.as(ann, placesNow)).keys()][0] ?? "";
    dir = mkdtempSync(join(tmpdir(), "oppi-named-"));
    const put = (path: string, text = path) => {
      mkdirSync(join(dir, path, ".."), { recursive: true });
      writeFileSync(join(dir, path), text);
    };
    for (const path of ["project/plan.md", "project/docs/install.md", "project/docs/a.md", "project/web/a.md", "project/web/ui/form.ts", "project/deep/docs/guide.md", "project/only-project.md", "outside/plan.md", "outside/other.md", "outside/quiet.md", "outside/folder/x.md"]) put(path);
    put("project/.env", "KEY=made-up");
    put("outside/.env", "KEY=made-up");
    put("outside/letter.txt", "-----BEGIN OPENSSH PRIVATE KEY-----\nmade-up\n");
    put("outside/big.bin", "");
    truncateSync(join(dir, "outside/big.bin"), NAMED_MAX + 1);
    symlinkSync(join(dir, "outside/other.md"), join(dir, "outside/link.md"));
    symlinkSync(join(dir, "outside/.env"), join(dir, "outside/looks-fine.txt"));
    put("outside/tokens.json", "{}");
    put("project/tokens.json", "{}");
    put("outside/my plan.md");
    symlinkSync(join(dir, "outside/tokens.json"), join(dir, "outside/looks-plain.txt"));
    symlinkSync("/dev/null", join(dir, "outside/device.md"));
    symlinkSync(join(dir, "outside/quiet.md"), join(dir, "project/docs/leads-out.md"));
    mkdirSync(join(pi.server.home, ".config/gh"), { recursive: true });
    writeFileSync(join(pi.server.home, ".config/gh/hosts.yml"), "oauth_token: made-up");
    aliases = ["/System/Volumes/Data", "/system/volumes/DATA", "/.nofollow", "/.NoFollow", "/.nofollow/System/Volumes/Data", "/System/Volumes/Preboot/../Data", "/.resolve/0", "/.resolve/1"].map((alias) => `${alias}${realpathSync(pi.server.home)}/.config/gh/hosts.yml`);
    const { dev, ino } = statSync(join(pi.server.home, ".config/gh/hosts.yml"));
    aliases.push(`/.vol/${dev}/${ino}`, realpathSync(pi.server.home).toUpperCase() + "/.config/gh/hosts.yml", "~/.config/GH/hosts.yml", `/Volumes/Macintosh HD${realpathSync(pi.server.home)}/.config/gh/hosts.yml`);
    writeFileSync(join(pi.server.home, "from-home.md"), "from-home");
    projectId = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Orchard", input: { folder: join(dir, "project") } }, ctx))).workspace;
    const names = ["plan.md:2", "link.md", ".env", "letter.txt", "big.bin", "looks-fine.txt", "tokens.json", "looks-plain.txt", "folder/", "swapped.md"].map((name) => `\`${dir}/outside/${name}\``);
    chat = await chatWith(`Look at ${names.join(", ")}, \`~/from-home.md\` and \`../outside/other.md\`. I ran \`git status\` in \`${dir}/outside/after-a-span.md\`, wrote \`file://${dir}/outside/my%20plan.md\` and saw ${aliases.map((each) => `\`${each}\``).join(" ")}. Not at ${dir}/outside/quiet.md.`);
    moved = await chatWith("`plan.md`");
    bob = await signedIn(await person(pi.server, { name: "Bob", in: [chat as never], role: "viewer" }, context), "bob-phone");
    mallory = await signedIn(await person(pi.server, { name: "Mallory", in: [], role: "viewer" }, context), "mallory-phone");
  });
  after(async () => {
    await pi.close();
    rmSync(dir, { recursive: true, force: true });
    assert.deepEqual(pi.errors(), []);
  });

  it("opens what is there, in the chat's folder, by its place or in full, and a folder as one", async () => {
    assert.deepEqual(await tap("plan.md"), file("plan.md"));
    assert.deepEqual(await tap("./docs/../docs/install.md"), file("docs/install.md"));
    assert.deepEqual(await tap("docs/"), folder("docs"));
    assert.deepEqual(await tap(join(realpathSync(dir), "project/docs/install.md")), file("docs/install.md"));
    assert.deepEqual(await tap(join(realpathSync(dir), "project/docs")), folder("docs"));
  });

  it("then finds what ends in it below: one, a choice, or none, and folders alone for one written so", async () => {
    assert.deepEqual(await tap("install.md"), file("docs/install.md"));
    assert.deepEqual(((await tap("a.md")).matches as JsonRecord[]).map(({ path }) => path).sort(), ["docs/a.md", "web/a.md"]);
    assert.deepEqual(await tap("ui/form.ts"), file("web/ui/form.ts"));
    assert.deepEqual(await tap("ui/"), folder("web/ui"));
    assert.deepEqual(await tap("orm.ts"), { matches: [] });
    assert.deepEqual(await tap("nothing.md"), { matches: [] });
    // Never offered: it leads out of the folder. And a full path has one place, as one from home.
    assert.deepEqual(await tap("leads-out.md"), { matches: [] });
    assert.deepEqual(await tap("/install.md"), OUTSIDE);
    assert.deepEqual(await tap("~/install.md"), OUTSIDE);
    assert.deepEqual(await tap(join(realpathSync(dir), "project/install.md")), { matches: [] });
  });

  it("opens the same as a press on Pi Roam's page", async () => {
    const { filePathReading } = await ofRoam("files/file-path.ts");
    const named = await pi.as(ann, async (ctx) => {
      const root = await resolveSessionRoot(ctx as Ctx, chat);
      const files = await ctx.get(Files, { workspace: root.workspace, machine: root.machine });
      const home = await untilValue(files.home, () => true, ctx);
      const run = () => async (work: (ctx: unknown) => Promise<unknown>) => ({ kind: "done", value: await work(ctx) });
      const reading = filePathReading(files, root.machine, root.folder, (home as { home: string }).home, run);
      const base = realpathSync(join(dir, "project"));
      const answers: Record<string, string[]> = {};
      for (const path of ["plan.md", "docs/", "docs/install.md", "install.md", "a.md", "ui/form.ts", "ui/", "nothing.md", join(base, "docs/a.md"), "../project/plan.md", "deep/docs/guide.md", "guide.md", "docs/guide.md"]) {
        const found = (await reading.check(path)) as { kind: string; subject?: { path: string }; found?: { subject: { path: string } }[] };
        answers[path] = (found.kind === "found" ? [found.subject!.path] : (found.found ?? []).map(({ subject }) => subject.path)).map((each) => each.replace(`${root.folder}/`, "").replace(`${base}/`, "")).sort();
      }
      return answers;
    });
    for (const [path, wanted] of Object.entries(named)) assert.deepEqual(((await tap(path)).matches as JsonRecord[]).map((each) => each.path).sort(), wanted, path);
    assert.deepEqual([named["install.md"], named["a.md"]?.length], [["docs/install.md"], 2]);
  });

  it("opens a file outside the folders only where a message of the chat names it, whole and to read", async () => {
    const plan = join(dir, "outside/plan.md");
    assert.deepEqual(await tap(plan), file(plan));
    assert.equal(await read(plan), "outside/plan.md");
    const other = join(realpathSync(dir), "outside/other.md");
    assert.deepEqual(await tap("../outside/other.md"), file(other));
    assert.equal(await read(other), "outside/other.md");
    assert.deepEqual(await tap("~/from-home.md"), file(join(pi.server.home, "from-home.md")));
    assert.equal(await read(join(pi.server.home, "from-home.md")), "from-home");
    assert.equal(await read(join(dir, "outside/link.md")), "outside/other.md");

    const spaced = join(dir, "outside/my plan.md");
    assert.deepEqual(await tap(spaced), file(spaced));
    assert.equal(await read(spaced), "outside/my plan.md");
    writeFileSync(join(dir, "outside/after-a-span.md"), "found");
    assert.equal(await read(join(dir, "outside/after-a-span.md")), "found");

    // Written, but not in backticks; in no message; in another chat; not there at all: one answer for all.
    const quiet = join(dir, "outside/quiet.md");
    const refused = `403 ${NOT_NAMED}`;
    assert.deepEqual(await tap(quiet), OUTSIDE);
    assert.equal(await read(quiet), refused);
    assert.deepEqual(await tap(plan, moved), OUTSIDE);
    assert.equal(await read(plan, moved), refused);
    for (const unnamed of [quiet, "outside/no-such-file.md", "outside/no-such-folder/x.md", "outside/device.md", "outside/quiet.md/x", "outside/folder/"].map((path) => (path === quiet ? path : join(dir, path)))) {
      assert.deepEqual(await tap(unnamed), OUTSIDE, unnamed);
      assert.equal(await read(unnamed), refused, unnamed);
    }
    for (const unnamed of ["~/no-such-file.md", "~/.config", "/etc/hosts", "../outside/quiet.md", "../outside/none.md"]) assert.deepEqual(await tap(unnamed), OUTSIDE, unnamed);
    assert.deepEqual(await tap(join(dir, "outside/no-such-file.md"), ""), OUTSIDE);
    assert.equal(await read(`${dir}/outside/../outside/plan.md`), refused);
  });

  it("never opens a folder there, a secret, a file too large, or a link that leads to one", async () => {
    const at = (name: string) => join(dir, "outside", name);
    assert.deepEqual(await tap(at("folder/")), OUTSIDE);
    assert.equal(await read(at("folder")), `403 ${NOT_NAMED}`);
    for (const name of [".env", "looks-fine.txt"]) assert.deepEqual(await tap(at(name)), { status: 403, error: "This file holds credentials, so it isn't shown here.", code: "credential_file" });
    for (const name of [".env", "looks-fine.txt", "letter.txt"]) assert.equal(await read(at(name)), "403 This file holds credentials, so it isn't shown here.", name);
    // Names that are only ordinary in a project, by the name written and by where it leads.
    for (const name of ["tokens.json", "looks-plain.txt"]) {
      assert.equal((await tap(at(name))).code, "credential_file", name);
      assert.equal(await read(at(name)), "403 This file holds credentials, so it isn't shown here.", name);
    }
    assert.deepEqual(await tap("tokens.json"), file("tokens.json"));
    assert.match(await read(at("big.bin")), /^413 /);
    assert.deepEqual((await tap(".env")).status, 403);
  });

  it("says of a link that leads out of the folders what it says of one that leads nowhere", async () => {
    const links = { "leads-out.md": "quiet.md", "leads-nowhere.md": "no-such-file.md", "leads-to-a-login.md": ".env", "leads-to-a-folder.md": "folder", "leads-to-a-device.md": "device.md" };
    for (const [name, target] of Object.entries(links)) if (name !== "leads-out.md") symlinkSync(join(dir, "outside", target), join(dir, "project/docs", name));
    for (const name of Object.keys(links))
      for (const written of [`docs/${name}`, join(realpathSync(dir), "project/docs", name)]) for (const who of [ann, bob]) assert.deepEqual(await tap(written, chat, who), { matches: [] }, `${who.name} ${written}`);
  });

  it("knows a login by every other name macOS has for its folder", async () => {
    for (const alias of aliases) {
      const answer = await read(alias.replace("~", realpathSync(pi.server.home)));
      assert.doesNotMatch(answer, /made-up/, alias);
      assert.match(answer, /^(403 This file holds credentials|40[34] |503 )/, alias);
      assert.deepEqual((await tap(alias)).matches ?? [], [], alias);
    }
  });

  it("says so when the computer holds the file back, instead of waiting", async () => {
    const held = createServer(() => {}).listen(0, "127.0.0.1");
    await new Promise((resolve) => held.once("listening", resolve));
    const plan = join(dir, "outside/plan.md");
    const answer = await pi.as(ann, (ctx) => readNamed(request("", { origin: "session", sessionId: chat, path: plan }), (held.address() as AddressInfo).port, ctx as Ctx, local(), undefined, 700));
    held.closeAllConnections();
    await new Promise((resolve) => held.close(resolve));
    assert.deepEqual((answer as unknown as { status: number; value: object }).status, 503);
    assert.deepEqual((answer as unknown as { value: object }).value, { error: NO_ANSWER });
  });

  it("stops when the file is swapped for a link while it is read", async () => {
    const swapped = join(dir, "outside/swapped.md");
    writeFileSync(swapped, "mine");
    await assert.rejects(
      pi.as(ann, async (ctx) => {
        const answer = (await readNamed(request("", { origin: "session", sessionId: chat, path: swapped }), pi.server.port, ctx as Ctx, local()))!;
        assert.equal(answer.kind, "bytes");
        unlinkSync(swapped);
        symlinkSync(join(dir, "project/.env"), swapped);
        if (answer.kind === "bytes") await answer.read(0, 4, ctx as Ctx);
      }),
    );
  });

  it("asks everything as the person: a viewer's folders, and nobody's who can't see the chat", async () => {
    assert.deepEqual(await tap("plan.md", chat, bob), file("plan.md"));
    const plan = join(dir, "outside/plan.md");
    assert.deepEqual(await tap(plan, chat, bob), OUTSIDE);
    assert.match(await read(plan, chat, bob), /^403 /);
    for (const path of ["plan.md", plan]) assert.equal((await tap(path, chat, mallory)).status, 404);
    assert.match(await read(plan, chat, mallory), /^404 /);
  });

  it("reads a document's path in its project, and gives no other way to a file outside", async () => {
    assert.deepEqual(await tap("install.md", ""), file("docs/install.md", "workspace"));
    assert.deepEqual(await tap(join(dir, "outside/plan.md"), ""), OUTSIDE);
    const asked = () => request("", { origin: "session", sessionId: chat, path: join(dir, "outside/plan.md") });
    await pi.as(ann, async (ctx) => {
      for (const answer of [await currentFileSidecars(asked(), ctx as Ctx, local()), await currentFileMediaInfo(asked(), ctx as Ctx, local()), await currentFile(asked(), pi.server.port, ctx as Ctx, local())])
        assert.equal((answer as unknown as { status: number }).status, 403);
      const put = request("", { origin: "session", sessionId: chat, path: join(dir, "outside/plan.md") }, { "content-type": "text/plain" }, "PUT");
      const saved = (await saveText(put, ctx as Ctx, { local } as never)) as unknown as { status: number };
      assert.ok(saved.status >= 400);
    });
    assert.equal(readFileSync(join(dir, "outside/plan.md"), "utf8"), "outside/plan.md");
  });

  it("finds a project's file by its full path from a chat that works elsewhere", async () => {
    mkdirSync(join(dir, "worktree"));
    writeFileSync(join(dir, "worktree/plan.md"), "the worktree's");
    await pi.as(ann, async (ctx) => {
      const { agent } = await openSession(ctx as Ctx, moved);
      const at = await untilValue(agent.location, (value) => value !== null, ctx);
      await withTicks(agent, "configure")!.moveLocation({ location: { machine: at!.machine, folder: join(dir, "worktree") } }, ctx);
    });
    assert.deepEqual(await tap("plan.md", moved), file("plan.md"));
    assert.equal(await read("plan.md", moved), "the worktree's");
    assert.deepEqual(await tap(join(realpathSync(dir), "project/only-project.md"), moved), file("only-project.md", "workspace"));
    assert.deepEqual(await tap("only-project.md", moved), { matches: [] });
  });
});
