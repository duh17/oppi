import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync, truncateSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { after, before, describe, it, mock } from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";
import { BACKGROUND_CONTEXT as context, type Ctx, until as untilValue, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { Files } from "@earendil-works/pi-roam/v1/files";
import { type HttpRequest, type HttpResponse, Marked } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { currentFile, currentFileMediaInfo, currentFileSidecars, resolveSessionRoot } from "../phone/browse.ts";
import { codeSpans, isGuarded, MANY_MAX, NAMED_MAX, namedPath, namedPaths, namesPath, NO_ANSWER, NOT_NAMED, placedPath, readNamed, Said, writtenPath } from "../phone/named.ts";
import { placesNow } from "../phone/places.ts";
import { pathForm, pathsIn, SaidPaths } from "../phone/said-paths.ts";
import { openSession } from "../phone/session.ts";
import { saveText } from "../phone/write.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

/** Pi Roam's own source `path`, which its page runs. */
const ofRoam = (path: string) => {
  const api = fileURLToPath(import.meta.resolve("@earendil-works/pi-roam/v1"));
  return import(`${api.slice(0, api.indexOf("/@earendil-works/pi-roam/") + "/@earendil-works/pi-roam/".length)}plugins/${path}`);
};

/** What a code span is as a path, by the app and by Pi Roam's page: one table for both. */
const { cases, messages, near } = JSON.parse(readFileSync(new URL("../../../protocol/path-mentions.json", import.meta.url), "utf8")) as { cases: { written: string; path: string | null }[]; messages: { text: string; paths: string[] }[]; near: { text: string; code: string; folders: string[] }[] };
it("reads a code span as a path exactly when Pi Roam's page does", async () => {
  const { pathOf } = (await ofRoam("transcript/answer-mentions.ts")) as { pathOf: (written: string) => string | undefined };
  const wanted = cases.map(({ written, path }) => [written, path]);
  for (const read of [pathOf, pathForm]) assert.deepEqual(cases.map(({ written }) => [written, read(written) ?? null]), wanted);
});

it("finds the folders a message names near a path as Pi Roam's page does, from 1.12 on", async () => {
  const { foldersNear } = (await ofRoam("transcript/answer-mentions.ts")) as { foldersNear?: (text: string, code: string) => readonly string[] };
  for (const { text, code, folders } of near) {
    assert.deepEqual(pathsIn(text).find(({ path }) => path === code)?.folders, folders, text);
    if (foldersNear) assert.deepEqual(foldersNear(text, code), folders, text);
  }
  // A list of thousands holds nobody up.
  const start = worked();
  pathsIn("`src/a.ts` `b.ts` ".repeat(20_000));
  assert.ok(worked() - start < 200);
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

it("knows where looking may bring up macOS's question, or wake another disk", () => {
  const guarded = (path: string, ...folders: string[]) => isGuarded("/Users/ann", folders, path);
  for (const path of ["/Users/ann/Documents/a.md", "/users/ANN/documents/a.md", "/Users/ann/Desktop", "/Users/ann/Downloads/x/y.pdf", "/Users/ann/Pictures/a.png", "/Users/ann/Library/Mobile Documents/com~apple~CloudDocs/a.md", "/Users/ann/Library/CloudStorage/Dropbox/a.md", "/Users/ann/Library/Containers/com.apple.Notes/a.md", "/Users/ann/Library/Group Containers/group.notes/a.md", "/Volumes/Backup/a.md", "/System/Volumes/Data/Users/ann/Documents/a.md", "/.nofollow/Users/ann/a.md"])
    assert.ok(guarded(path, "/Users/ann/work") && guarded(path, "/Users/ann"), path);
  for (const path of ["/Users/ann/notes/a.md", "/etc/hosts", "/tmp/a.png", "/Users/ann/Documents2/a.md", "/Users/ann/work/Documents/a.md", "/Users/ann/Library/Logs/a.log"]) assert.ok(!guarded(path, "/Users/ann/work"), path);
  // A project that lies there itself, and what is beside it.
  assert.ok(!guarded("/Users/ann/Documents/shop/a.md", "/Users/ann/Documents/shop"));
  assert.ok(guarded("/Users/ann/Documents/other/a.md", "/Users/ann/Documents/shop"));
  assert.ok(!guarded("/Volumes/Work/shop/a.md", "/Volumes/Work/shop"));
  assert.ok(guarded("/Volumes/Backup/a.md", "/Volumes/Work/shop"));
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
  /** Has Use on the computer, as Ann has, until it is taken away. */
  let dana: PagePerson;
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
  const tap = (path: string, sessionId: string | undefined = chat, who = ann, near: string[] = []) =>
    pi.as(who, async (ctx) => {
      const asked = request("", { path, ...(sessionId ? { sessionId } : {}) });
      for (const folder of near) asked.query.append("near", folder);
      const { status = 200, value } = (await namedPath(asked, ctx as Ctx, projectId as never, local())) as unknown as { status?: number; value: JsonRecord };
      return status === 200 ? value : { status, ...value };
    });
  /** What the app marks of `paths`, each with the folders named near it. */
  const marked = (paths: (string | { path: string; near: string[] })[], sessionId: string | undefined = chat, who = ann, ms?: number) =>
    pi.as(who, async (ctx) => {
      const body = { sessionId, paths: paths.map((path) => (typeof path === "string" ? { path } : path)) };
      const { status, value } = (await namedPaths({ ...request("", {}), json: async () => body } as HttpRequest, ctx as Ctx, projectId as never, local(), ms)) as unknown as { status?: number; value: JsonRecord };
      return (value.kinds ?? { status }) as string[];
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
  /** A chat in the project whose agent answers `answer`, asked with `ask`'s words. */
  const chatWith = async (answer: string, ask = async (_chat: string) => "Which files?") => {
    const provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script: [answer], name: `Faux ${(models += 1)}` }, context);
    const { workspace } = await pi.at(ann, projectId, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Files", input: { model: { provider, model: "faux-1", thinking: "off" } } }, ctx));
    const words = await ask(workspace);
    await pi.as(ann, async (ctx) => void (await withTicks((await openSession(ctx as Ctx, workspace)).feed, "send")?.submit({ parts: [words], whenBusy: "followUp", requestId: `${workspace}1` as never }, ctx)));
    for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
      const entries = await pi.as(ann, async (ctx) => (await withTicks((await openSession(ctx as Ctx, workspace)).feed, "read")!.entries({ order: "descending", limit: 20 }, ctx)).items);
      if (JSON.stringify(entries).includes(JSON.stringify(answer).slice(1, -1))) break;
      if (Date.now() > end) throw new Error("No answer came.");
    }
    return workspace;
  };
  /** A file `name` in the folder for what is sent to `sessionId`: outside the chat's folder, and all who may see the chat reach it. */
  const upload = (sessionId: string, name: string) =>
    pi.as(ann, async (ctx) => {
      const root = await resolveSessionRoot(ctx as Ctx, sessionId);
      const { path } = await (await ctx.get(Files, { workspace: root.workspace, machine: root.machine })).attach({ name }, ctx);
      writeFileSync(path, name);
      return path;
    });

  /** `path`, which has a blank in it, as a message names it. */
  const quoted = (path: string) => `\`${pathToFileURL(path).href}\``;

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
    dana = await signedIn(await person(pi.server, { name: "Dana", in: [projectId as never], role: "editor" }, context), "dana-phone");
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
    for (const path of ["/install.md", "~/install.md"]) assert.deepEqual([await tap(path), await tap(path, chat, bob)], [{ matches: [] }, OUTSIDE]);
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
        const found = (await reading.check(path, [])) as { kind: string; subject?: { path: string }; found?: { subject: { path: string } }[] };
        answers[path] = (found.kind === "found" ? [found.subject!.path] : (found.found ?? []).map(({ subject }) => subject.path)).map((each) => each.replace(`${root.folder}/`, "").replace(`${base}/`, "")).sort();
      }
      return answers;
    });
    for (const [path, wanted] of Object.entries(named)) assert.deepEqual(((await tap(path)).matches as JsonRecord[]).map((each) => each.path).sort(), wanted, path);
    assert.deepEqual([named["install.md"], named["a.md"]?.length], [["docs/install.md"], 2]);
  });

  it("tries a path in the folders its answer names near it, the nearest first, as Pi Roam's page does", async () => {
    // Without the folders these are a choice, or not found.
    assert.deepEqual(await tap("a.md", chat, ann, ["web/"]), file("web/a.md"));
    assert.deepEqual(await tap("a.md", chat, ann, ["deep/", "docs/", "web/"]), file("docs/a.md"));
    assert.deepEqual(await tap("a.md", chat, ann, ["none/", "plan.md/", "deep/", "docs/"]).then(({ matches }) => (matches as JsonRecord[]).length), 2);
    assert.deepEqual(await tap("../ui/form.ts", chat, ann, ["web/ui/"]), file("web/ui/form.ts"));
    assert.deepEqual(await tap("plan.md", chat, ann, ["docs/"]), file("plan.md"));
    // One outside too for who has Use there, once they tap it. A secret is never offered.
    assert.deepEqual(await tap("quiet.md", chat, ann, [join(dir, "outside/")]), file(join(dir, "outside/quiet.md")));
    assert.deepEqual(await tap("quiet.md", chat, bob, [join(dir, "outside/")]), { matches: [] });
    assert.deepEqual(await marked([{ path: "quiet.md", near: [join(dir, "outside/")] }]), ["none"]);
    assert.deepEqual(await tap("tokens.json", chat, ann, ["../outside/"]), file("tokens.json"));
    assert.deepEqual(await marked([{ path: "id_rsa", near: ["~/.ssh/"] }, { path: "hosts.yml", near: ["~/.config/gh/"] }]), ["none", "none"]);
  });

  it("marks of many paths those a tap opens, and says of all others one thing", async () => {
    const plan = join(dir, "outside/plan.md");
    const paths = ["plan.md", "docs/", "install.md", "a.md", "ui/", plan, "docs/leads-out.md", join(dir, "outside/quiet.md"), "JSON.stringify", "/server/info", "gone.ts", ".env", join(dir, "outside/folder/"), join(dir, "outside/no-such-file.md"), join(dir, "outside/.env")];
    const kinds = ["file", "directory", "file", "file", "directory", "file", "file", "file", ...Array(7).fill("none")];
    assert.deepEqual(await marked(paths), kinds);
    for (const [index, path] of paths.entries()) assert.equal(((await tap(path)).matches as JsonRecord[] | undefined)?.length ?? 0, kinds[index] === "none" ? 0 : path === "a.md" ? 2 : 1, path);
    // As the person: a viewer has no file outside, somebody else not even an answer.
    assert.deepEqual(await marked(["plan.md", plan], chat, bob), ["file", "none"]);
    assert.deepEqual(await marked(["plan.md"], chat, mallory), { status: 404 });
    assert.deepEqual(await marked(["install.md", plan], ""), ["file", "none"]);
    assert.deepEqual(await marked([]), []);
    for (const wrong of [Array(MANY_MAX + 1).fill("plan.md"), [""], [{ path: "a.md", near: [7] }], [null]]) assert.deepEqual(await marked(wrong as never), { status: 400 });
    // Out of time: what wasn't looked for is not said to be missing.
    assert.deepEqual(await marked(["plan.md", "gone.ts"], chat, ann, 0), ["unknown", "unknown"]);
  });

  it("looks only at a tap where macOS might ask, and says so", async () => {
    const letter = join(realpathSync(pi.server.home), "Documents/letter.md");
    mkdirSync(join(letter, ".."), { recursive: true });
    writeFileSync(letter, "Dear Bob");
    const lettered = await chatWith(`I wrote \`~/Documents/letter.md\`, not \`~/Documents/other.md\` or \`${letter}\`, and \`~/from-home.md\`.`);
    assert.deepEqual(await marked(["~/Documents/letter.md", "~/Documents/other.md", letter, "/Volumes/none/x.md", "~/from-home.md"], lettered), ["unseen", "unseen", "unseen", "unseen", "file"]);
    assert.deepEqual(await tap("~/Documents/letter.md", lettered), file(letter));
    assert.deepEqual(await tap("~/Documents/other.md", lettered), { matches: [] });
    // One that no message of the chat names as well.
    // The app reads by itself too, as for a tile: that isn't a tap, by the file's own place or by a link to it.
    const link = join(dir, "outside/letter.md");
    symlinkSync(letter, link);
    for (const path of [letter, link]) assert.equal(await read(path), `403 ${NOT_NAMED}`);
    assert.equal(await read(letter, lettered), "Dear Bob");
    assert.deepEqual([await marked([letter]), await tap(letter), await read(letter)], [["unseen"], file(letter), "Dear Bob"]);
    // Her tap, in this chat: nobody else's.
    assert.equal(await read(letter, moved), `403 ${NOT_NAMED}`);
    assert.equal(await read(letter, chat, dana), `403 ${NOT_NAMED}`);
    // By a folder named near it neither: that is no link.
    assert.deepEqual(await marked([{ path: "letter.md", near: ["~/Documents/"] }], lettered), ["none"]);
    // In a project's folder as in any: the chat's own is looked at wherever it is.
    assert.deepEqual(await marked(["plan.md"], lettered), ["file"]);
  });

  it("parses no message for paths nobody tapped, whatever is in it", async () => {
    const plan = join(dir, "outside/plan.md");
    const hostile = (times: number) => `${"**a_".repeat(times)} \`${plan}\` and \`${join(dir, "outside/none.md")}\``;
    // Bob has no Use on the computer: for him the messages are looked through.
    const names: string[] = [];
    const said = await chatWith(hostile(2000), async (made) => {
      await pi.at(ann, made, (held, ctx) => held.setRole({ party: { kind: "person", person: bob.person as never }, role: "viewer" }, ctx));
      names.push(await upload(made, "sent.md"), await upload(made, "quiet.md"));
      return `${"**a_".repeat(2000)} ${quoted(names[0]!)}`;
    });
    const parsed = mock.method(Marked.prototype, "lexer");
    try {
      const views = [{ id: 1, kind: "pi.assistant", model: [{ role: "assistant", content: [{ type: "text", text: hostile(4000) }] }] }];
      const sent = await pi.as(ann, async (ctx) => {
        const paths = SaidPaths.of(ctx as Ctx, said, local() as never);
        paths.begin(views);
        await new Promise((resolve) => setTimeout(resolve, 1000));
        return paths.add(views)?.finally(() => paths.close());
      });
      assert.deepEqual(sent?.map(({ paths }) => paths), [{ [plan]: "file" }]);
      assert.deepEqual(await marked([plan, join(dir, "outside/none.md")], said), ["file", "none"]);
      assert.deepEqual(await marked(names, said, bob), ["file", "none"]);
      assert.equal(parsed.mock.callCount(), 0);
      // A tap still does, and it counts here.
      assert.deepEqual(await tap(names[0]!, said, bob), file(names[0]!));
      assert.ok(parsed.mock.callCount() > 0);
    } finally {
      parsed.mock.restore();
    }
  });

  it("opens any file outside the folders for who has Use on the computer, named by a message or not, whole and to read", async () => {
    const plan = join(dir, "outside/plan.md");
    const other = join(realpathSync(dir), "outside/other.md");
    const quiet = join(dir, "outside/quiet.md");
    for (const who of [ann, dana])
      for (const sessionId of [chat, moved])
        for (const path of [plan, other, quiet]) {
          assert.deepEqual(await tap(path, sessionId, who), file(path));
          assert.equal(await read(path, sessionId, who), path.slice(path.indexOf("outside/")));
        }
    assert.deepEqual(await tap("../outside/other.md"), file(other));
    assert.deepEqual(await tap("~/from-home.md"), file(join(pi.server.home, "from-home.md")));
    assert.equal(await read(join(pi.server.home, "from-home.md")), "from-home");
    assert.equal(await read(join(dir, "outside/link.md")), "outside/other.md");
    const spaced = join(dir, "outside/my plan.md");
    assert.deepEqual(await tap(spaced), file(spaced));
    assert.equal(await read(spaced), "outside/my plan.md");
    // What isn't there is said to be missing, and what is no file isn't opened.
    for (const none of ["no-such-file.md", "no-such-folder/x.md", "quiet.md/x"].map((path) => join(dir, "outside", path))) {
      assert.deepEqual(await tap(none), { matches: [] }, none);
      assert.equal(await read(none), "404 Not found", none);
    }
    assert.deepEqual(await tap(join(dir, "outside/folder/")), OUTSIDE);
    assert.deepEqual((await tap(join(dir, "outside/device.md"))).matches ?? [], []);
    assert.match(await read(join(dir, "outside/device.md")), /^\d{3} /);
    assert.equal(await read(`${dir}/outside/../outside/plan.md`), `403 ${NOT_NAMED}`);
    // Not from a document of the project, which has no chat to read it by.
    assert.deepEqual(await tap(quiet, ""), OUTSIDE);
  });

  it("opens one for anybody else only where a message of the chat names it, and only what Pi Roam lets them read", async () => {
    const [named, unnamed] = [await upload(chat, "sent.md"), await upload(chat, "unsaid.md")];
    const refused = `403 ${NOT_NAMED}`;
    assert.deepEqual([await tap(named, chat, bob), await read(named, chat, bob)], [OUTSIDE, refused]);
    await pi.as(ann, async (ctx) => void (await withTicks((await openSession(ctx as Ctx, chat)).feed, "send")?.submit({ parts: [`Sent ${quoted(named)}, not ${unnamed}.`], whenBusy: "followUp", requestId: `${chat}2` as never }, ctx)));
    for (const end = Date.now() + 20_000; (await read(named, chat, bob)) !== "sent.md"; await new Promise((resolve) => setTimeout(resolve, 20))) assert.ok(Date.now() < end);
    assert.deepEqual(await tap(named, chat, bob), file(named));
    // Written, but not in backticks; in no message; not there at all; named, but not his to read: one answer for all.
    const [plan, quiet] = [join(dir, "outside/plan.md"), join(dir, "outside/quiet.md")];
    for (const path of [unnamed, join(unnamed, "../none.md"), plan, quiet, join(dir, "outside/no-such-file.md"), join(dir, "outside/folder/"), "/etc/hosts", join(pi.server.home, "none.md")]) {
      assert.deepEqual(await tap(path, chat, bob), OUTSIDE, path);
      assert.match(await read(path, chat, bob), /^403 /, path);
      if (path !== plan) assert.equal(await read(path, chat, bob), refused, path);
    }
    assert.deepEqual(await marked([named, unnamed, plan, quiet], chat, bob), ["file", "none", "none", "none"]);
    assert.equal(await read(unnamed), "unsaid.md");
  });

  it("ends with the right: the next look, and a file on its way", async () => {
    const quiet = join(dir, "outside/quiet.md");
    await pi.as(dana, async (ctx) => {
      const answer = (await readNamed(request("", { origin: "session", sessionId: chat, path: quiet }), pi.server.port, ctx as Ctx, local()))!;
      assert.ok(answer.kind === "bytes");
      assert.equal(Buffer.from(await answer.read(0, 3, ctx as Ctx)).toString(), "out");
      await pi.at(ann, projectId, (held, by) => held.setRole({ party: { kind: "person", person: dana.person as never }, role: "viewer" }, by));
      for (const end = Date.now() + 20_000; (await read(quiet, chat, dana)) !== `403 ${NOT_NAMED}`; await new Promise((resolve) => setTimeout(resolve, 20))) assert.ok(Date.now() < end);
      await assert.rejects(async () => answer.read(3, 3, ctx as Ctx));
    });
    assert.deepEqual([await tap(quiet, chat, dana), await marked([quiet, "plan.md"], chat, dana)], [OUTSIDE, ["none", "file"]]);
  });

  it("never opens a folder there, a secret, a file too large, or a link that leads to one", async () => {
    const at = (name: string) => join(dir, "outside", name);
    assert.deepEqual(await tap(at("folder/")), OUTSIDE);
    assert.equal(await read(at("folder")), `403 ${NOT_NAMED}`);
    for (const name of [".env", "looks-fine.txt"]) assert.deepEqual(await tap(at(name)), { status: 403, error: "This file holds credentials, so it isn't shown here.", code: "credential_file" });
    // Named by a message or not.
    writeFileSync(join(dir, "outside/id_rsa"), "made-up");
    symlinkSync(join(dir, "outside/id_rsa"), join(dir, "outside/unsaid.txt"));
    for (const name of ["id_rsa", "unsaid.txt"]) for (const sessionId of [chat, moved]) assert.equal((await tap(at(name), sessionId)).code, "credential_file", name);
    assert.deepEqual(await marked([at("id_rsa"), at("unsaid.txt")]), ["none", "none"]);
    for (const name of [".env", "looks-fine.txt", "letter.txt", "id_rsa", "unsaid.txt"]) assert.equal(await read(at(name)), "403 This file holds credentials, so it isn't shown here.", name);
    // Names that are only ordinary in a project, by the name written and by where it leads.
    for (const name of ["tokens.json", "looks-plain.txt"]) {
      assert.equal((await tap(at(name))).code, "credential_file", name);
      assert.equal(await read(at(name)), "403 This file holds credentials, so it isn't shown here.", name);
    }
    assert.deepEqual(await tap("tokens.json"), file("tokens.json"));
    for (const sessionId of [chat, moved]) assert.match(await read(at("big.bin"), sessionId), /^413 /);
    assert.deepEqual((await tap(".env")).status, 403);
  });

  it("says of a link that leads out of the folders what it says of one that leads nowhere, but to who has Use there", async () => {
    const links = { "leads-out.md": "quiet.md", "leads-nowhere.md": "no-such-file.md", "leads-to-a-login.md": ".env", "leads-to-a-folder.md": "folder", "leads-to-a-device.md": "device.md" };
    for (const [name, target] of Object.entries(links)) if (name !== "leads-out.md") symlinkSync(join(dir, "outside", target), join(dir, "project/docs", name));
    for (const name of Object.keys(links))
      for (const written of [`docs/${name}`, join(realpathSync(dir), "project/docs", name)]) assert.deepEqual(await tap(written, chat, bob), { matches: [] }, written);
    assert.deepEqual(await tap("docs/leads-out.md"), file(join(realpathSync(dir), "project/docs/leads-out.md")));
    assert.equal((await tap("docs/leads-to-a-login.md")).code, "credential_file");
    for (const name of ["leads-nowhere.md", "leads-to-a-folder.md", "leads-to-a-device.md"]) assert.deepEqual((await tap(`docs/${name}`)).matches ?? [], [], name);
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

  it("opens a file outside also once the chat's folder is gone, by the same right, and says of the folder that it is", async () => {
    const [gone, plan, quiet] = ["worktree", "outside/plan.md", "outside/quiet.md"].map((path) => join(dir, path)) as [string, string, string];
    let sent = "";
    const chatIn = await chatWith(`Moved to \`${plan}\`.`, async (made) => {
      await pi.at(ann, made, (held, ctx) => held.setRole({ party: { kind: "person", person: bob.person as never }, role: "viewer" }, ctx));
      sent = await upload(made, "kept.md");
      return `Keep ${quoted(sent)}.`;
    });
    mkdirSync(gone, { recursive: true });
    await pi.as(ann, async (ctx) => {
      const { agent } = await openSession(ctx as Ctx, chatIn);
      const at = await untilValue(agent.location, (value) => value !== null, ctx);
      await withTicks(agent, "configure")!.moveLocation({ location: { machine: at!.machine, folder: gone } }, ctx);
    });
    rmSync(gone, { recursive: true });
    // With Use: named by a message or not.
    for (const path of [plan, quiet]) assert.deepEqual([await tap(path, chatIn), await read(path, chatIn)], [file(path), path.slice(path.indexOf("outside/"))]);
    assert.deepEqual(await tap(join(realpathSync(dir), "project/only-project.md"), chatIn), file("only-project.md", "workspace"));
    assert.equal((await tap(join(dir, "outside/.env"), chatIn)).code, "credential_file");
    assert.match(await read(join(dir, "outside/.env"), chatIn), /^403 This file holds credentials/);
    // Without: Pi Roam refuses the folder itself, so a named file, any other and none get one answer.
    for (const path of [sent, quiet, join(dir, "outside/none.md")]) assert.deepEqual([(await tap(path, chatIn, bob)).status, await read(path, chatIn, bob)], [403, "403 You don't have permission to view files here."], path);
    assert.deepEqual(await marked([plan, quiet, "plan.md", join(gone, "plan.md")], chatIn), ["file", "file", "none", "none"]);
    for (const path of ["plan.md", "../outside/plan.md", join(realpathSync(dir), "worktree/plan.md")]) assert.deepEqual(await tap(path, chatIn), { status: 404, error: "This folder is no longer on the computer.", code: "no_folder" }, path);
  });
});
