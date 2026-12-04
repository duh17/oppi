import {
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import {
  defineServerDoc,
  ownServerDoc,
  ServerDocConflict,
  ServerDocUnavailable,
  serveServerDocs,
  type ServerDoc,
} from "../src/plugin-server-docs.js";
import { makeTempDir } from "./harness/temp-dir.js";

// A plugin's server document: a revisioned JSON file in `<dataDir>/plugins/<plugin>/`, changed
// read-modify-write in one step, never written over a file it cannot read.

afterEach(() => serveServerDocs(undefined));

interface Notes {
  notes: string[];
}

/** A document of `kind` owned by `plugin`, over a fresh `<dataDir>/plugins`. */
function notesDoc(plugin = "acme-notes", root = join(makeTempDir("oppi-server-docs-"), "plugins")) {
  serveServerDocs(root);
  const doc = defineServerDoc<Notes>({
    kind: "acme.notes",
    version: 2,
    scope: "server",
    initial: () => ({ notes: [] }),
    check: (value) => typeof value === "object" && value !== null && "notes" in value,
    migrate: (value, version) =>
      version === 1 && Array.isArray(value) ? { notes: value as string[] } : undefined,
  });
  ownServerDoc(doc as ServerDoc, plugin);
  return { doc, root, file: join(root, encodeURIComponent(plugin), "acme.notes.json") };
}

describe("server documents", () => {
  it("starts at initial, bumps the revision once per change, and writes nothing for no change", () => {
    const { doc, file } = notesDoc("@acme/notes");
    expect(doc.read()).toEqual({ revision: 0, value: { notes: [] } });
    expect(existsSync(file)).toBe(false);
    expect(doc.update((value) => void value.notes.push("one"))).toEqual({
      revision: 1,
      value: { notes: ["one"] },
      changed: true,
    });
    // A scoped package name is one folder of its own.
    expect(file).toContain("%40acme%2Fnotes");
    expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({
      kind: "acme.notes",
      version: 2,
      revision: 1,
      value: { notes: ["one"] },
    });
    expect(doc.update((value) => ({ notes: [...value.notes] }))).toMatchObject({
      revision: 1,
      changed: false,
    });
    // Only the file itself is in the folder: no temp file left behind.
    expect(readdirSync(join(file, ".."))).toEqual(["acme.notes.json"]);
  });

  it("reads what an earlier server wrote, as a new definition of the same plugin and kind", () => {
    const { doc, root } = notesDoc();
    doc.update((value) => void value.notes.push("kept"));
    // A restart: the plugin loads again and declares its document anew.
    const again = notesDoc("acme-notes", root).doc;
    expect(again.read()).toEqual({ revision: 1, value: { notes: ["kept"] } });
    // Another plugin's document of the same kind is its own.
    expect(notesDoc("other", root).doc.read()).toEqual({ revision: 0, value: { notes: [] } });
  });

  it("refuses a change against a revision that moved, and keeps the change that moved it", () => {
    const { doc } = notesDoc();
    const seen = doc.read();
    doc.update((value) => void value.notes.push("first"));
    expect(() =>
      doc.update((value) => void value.notes.push("stale"), { baseRevision: seen.revision }),
    ).toThrow(ServerDocConflict);
    expect(doc.read()).toEqual({ revision: 1, value: { notes: ["first"] } });
    expect(
      doc.update((value) => void value.notes.push("second"), { baseRevision: 1 }).revision,
    ).toBe(2);
  });

  it("stores nothing a change makes that its check refuses, so the next read still works", () => {
    const { doc, file } = notesDoc();
    doc.update((value) => void value.notes.push("kept"));
    const bytes = readFileSync(file, "utf8");
    expect(() => doc.update(() => ({ other: 1 }) as unknown as Notes)).toThrow();
    expect(readFileSync(file, "utf8")).toBe(bytes);
    expect(doc.read()).toEqual({ revision: 1, value: { notes: ["kept"] } });
  });

  it("tells each watcher after a change, and not after a change that changed nothing", () => {
    const { doc } = notesDoc();
    let told = 0;
    const stop = doc.watch(() => (told += 1));
    doc.update((value) => void value.notes.push("a"));
    doc.update(() => undefined);
    expect(told).toBe(1);
    stop();
    doc.update((value) => void value.notes.push("b"));
    expect(told).toBe(1);
  });

  it("leaves a damaged file as it is and the document unavailable", () => {
    for (const bytes of [
      "{not json",
      JSON.stringify({ kind: "acme.notes", version: 2, revision: 3, value: { other: 1 } }),
      JSON.stringify({ kind: "acme.other", version: 2, revision: 3, value: { notes: [] } }),
      // A newer version this plugin cannot read, and an older one it cannot migrate.
      JSON.stringify({ kind: "acme.notes", version: 3, revision: 3, value: { notes: [] } }),
      JSON.stringify({ kind: "acme.notes", version: 1, revision: 3, value: { notes: 1 } }),
    ]) {
      const { doc, file } = notesDoc();
      mkdirSync(join(file, ".."), { recursive: true });
      writeFileSync(file, bytes);
      expect(() => doc.read()).toThrow(ServerDocUnavailable);
      expect(() => doc.update((value) => void value.notes.push("x"))).toThrow(ServerDocUnavailable);
      expect(readFileSync(file, "utf8")).toBe(bytes);
    }
  });

  it("migrates an older version it knows, and writes it as the current one on the next change", () => {
    const { doc, file } = notesDoc();
    mkdirSync(join(file, ".."), { recursive: true });
    writeFileSync(
      file,
      JSON.stringify({ kind: "acme.notes", version: 1, revision: 4, value: ["a"] }),
    );
    expect(doc.read()).toEqual({ revision: 4, value: { notes: ["a"] } });
    doc.update((value) => void value.notes.push("b"));
    expect(JSON.parse(readFileSync(file, "utf8"))).toMatchObject({ version: 2, revision: 5 });
  });

  it("never reads or writes through a link: a linked file or folder leaves it unavailable", () => {
    // The file a link.
    const linked = notesDoc();
    const elsewhere = join(makeTempDir("oppi-server-docs-target-"), "notes.json");
    writeFileSync(
      elsewhere,
      JSON.stringify({ kind: "acme.notes", version: 2, revision: 1, value: { notes: [] } }),
    );
    mkdirSync(join(linked.file, ".."), { recursive: true });
    symlinkSync(elsewhere, linked.file);
    expect(() => linked.doc.update((value) => void value.notes.push("x"))).toThrow(
      ServerDocUnavailable,
    );
    // A link to nowhere is damage too, not a file never written.
    const dangling = notesDoc();
    mkdirSync(join(dangling.file, ".."), { recursive: true });
    symlinkSync(join(elsewhere, "..", "missing.json"), dangling.file);
    expect(() => dangling.doc.read()).toThrow(ServerDocUnavailable);
    // The plugin's folder a link.
    const folder = notesDoc();
    const target = makeTempDir("oppi-server-docs-folder-");
    mkdirSync(folder.root, { recursive: true });
    symlinkSync(target, join(folder.file, ".."));
    expect(() => folder.doc.update((value) => void value.notes.push("x"))).toThrow(
      ServerDocUnavailable,
    );
    expect(readdirSync(target)).toEqual([]);
    expect(JSON.parse(readFileSync(elsewhere, "utf8")).value).toEqual({ notes: [] });
  });

  it("is unavailable until a plugin contributes it", () => {
    serveServerDocs(join(makeTempDir("oppi-server-docs-"), "plugins"));
    const loose = defineServerDoc({
      kind: "acme.loose",
      version: 1,
      scope: "server",
      initial: () => ({}),
    });
    expect(() => loose.read()).toThrow(/list it in definePlugin\(\{ serverDocs \}\)/);
  });
});
