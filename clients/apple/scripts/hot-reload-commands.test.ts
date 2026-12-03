import { describe, expect, test } from "bun:test";
import {
  buildObject, buildObjectRefusal, frontendCommands, hostObjectRefusals, parseWaitArgs, type ReloadEvent, shellWords, singleFileCommand, staleSources,
  waitVerdict,
} from "./hot-reload-commands";

const frontend = "/Xcode.app/usr/bin/swift-frontend";

function logLine(module: string, primaries: string[], extra: string[] = []): string {
  const outputs = primaries.flatMap((file) => ["-o", file.replace(/\.swift$/, ".o")]);
  return [
    "    cd /work/clients/apple",
    `    builtin-swiftTaskExecution -- ${frontend} -frontend -c -filelist /dd/sources-1 ${primaries
      .map((file) => `-primary-file ${file.replace(/ /g, "\\ ")}`)
      .join(" ")} -supplementary-output-file-map /dd/map -module-name ${module} ${extra.join(" ")} ${outputs.join(" ")} -index-unit-output-path /x.o`,
  ].join("\n");
}

describe("hot-reload frontend commands", () => {
  test("shell words keep escaped spaces and quoted arguments whole", () => {
    expect(shellWords(`a b\\ c 'd e' "f \\"g\\""`)).toEqual(["a", "b c", "d e", 'f "g"']);
  });

  test("every primary of a batch maps to that batch's command and working directory", () => {
    const commands = frontendCommands(logLine("Oppi", ["/src/A.swift", "/src/My File.swift"]));
    expect(commands.get("/src/My File.swift")?.cwd).toBe("/work/clients/apple");
    expect(commands.get("/src/A.swift")?.argv[0]).toBe(frontend);
  });

  test("a file the app and an extension both compile keeps the app module's command; an extension-only file has none", () => {
    const shared = "/src/Shared.swift";
    const log = [
      logLine("Oppi", [shared]), logLine("OppiShareExtension", [shared]), logLine("OppiShareExtension", ["/src/Only.swift"]),
    ].join("\n");
    const commands = frontendCommands(log);
    const argv = commands.get(shared)!.argv;
    expect(argv[argv.indexOf("-module-name") + 1]).toBe("Oppi");
    expect(commands.has("/src/Only.swift")).toBe(false);
  });

  test("the one-file command has one primary, one object, and no batch outputs", () => {
    const command = frontendCommands(logLine("Oppi", ["/src/A.swift", "/src/B.swift"])).get("/src/B.swift")!;
    const argv = singleFileCommand(command, "/src/B.swift", "/out/1.o");
    expect(argv.filter((arg) => arg === "-primary-file")).toHaveLength(1);
    expect(argv[argv.indexOf("-primary-file") + 1]).toBe("/src/B.swift");
    // The file list already names A.swift: repeating it as an input is an error.
    expect(argv).not.toContain("/src/A.swift");
    expect(argv.filter((arg) => arg === "-o")).toHaveLength(1);
    expect(argv.at(-1)).toBe("/out/1.o");
    expect(argv).not.toContain("-supplementary-output-file-map");
    expect(argv).not.toContain("-index-unit-output-path");
  });

  test("the build object of a file is the -o paired with its primary", () => {
    const command = frontendCommands(logLine("Oppi", ["/src/A.swift", "/src/B.swift"])).get("/src/B.swift")!;
    expect(buildObject(command, "/src/B.swift")).toBe("/src/B.o");
    expect(buildObject(command, "/src/C.swift")).toBeUndefined();
  });

  test("without a file list the other primaries stay as plain inputs", () => {
    const command = { cwd: "/w", argv: [frontend, "-frontend", "-c", "-primary-file", "/a.swift", "-primary-file", "/b.swift", "-o", "/a.o", "-o", "/b.o"] };
    expect(singleFileCommand(command, "/b.swift", "/out.o")).toEqual([frontend, "-frontend", "-c", "/a.swift", "-primary-file", "/b.swift", "-o", "/out.o"]);
  });
});

describe("hot-reload wait verdict", () => {
  const file = "/src/A.swift";
  const load = (sourceMtimeMs: number, extra: Partial<ReloadEvent> = {}): ReloadEvent =>
    ({ event: "load", ok: true, file, sourceMtimeMs, saveToScreenMs: 900, ...extra });

  test("a load of an older save never passes, and one of the current save does", () => {
    expect(waitVerdict([load(100)], file, 200)).toEqual({ kind: "pending" });
    expect(waitVerdict([load(100), load(200)], file, 200)).toEqual({ kind: "reloaded", message: `reloaded ${file} (save to screen 900 ms)` });
  });

  test("a compile failure of the current save fails even after an earlier good load", () => {
    const failure: ReloadEvent = {
      event: "compile", ok: false, file, sourceMtimeMs: 200, errors: [{ file, line: 3, column: 7, message: "cannot find 'x' in scope" }],
    };
    expect(waitVerdict([load(100), failure], file, 200)).toEqual({ kind: "failed", lines: [`${file}:3:7: error: cannot find 'x' in scope`] });
  });

  test("a refused load fails with every reason and the rebuild advice", () => {
    const refused = load(200, { ok: false, refused: true, error: "first", reasons: ["first", "second"] });
    const verdict = waitVerdict([refused], file, 200);
    expect(verdict.kind).toBe("failed");
    const lines = verdict.kind === "failed" ? verdict.lines : [];
    expect(lines.slice(0, 2)).toEqual([`${file}:1:1: error: reload refused: first`, `${file}:1:1: error: reload refused: second`]);
    expect(lines[2]).toContain("rebuild and relaunch");
  });

  test("a load names the types the new code duplicates", () => {
    const verdict = waitVerdict([load(200, { duplicatedTypes: ["Oppi.UsageRange", "Oppi.UsageSource"] })], file, 200);
    expect(verdict.kind === "reloaded" && verdict.message.split("\n")[1]).toContain("Oppi.UsageRange, Oppi.UsageSource");
  });

  test("another file's events do not count", () => {
    expect(waitVerdict([{ ...load(300), file: "/src/B.swift" }], file, 200)).toEqual({ kind: "pending" });
  });

  test("--timeout takes its value wherever it stands", () => {
    expect(parseWaitArgs(["--timeout", "60", "File.swift"])).toEqual({ file: "File.swift", timeoutSeconds: 60 });
    expect(parseWaitArgs(["File.swift"])).toEqual({ file: "File.swift", timeoutSeconds: 30 });
  });
});

describe("hot-reload build object freshness", () => {
  test("an object written after the running app was linked refuses; one from its build passes", () => {
    expect(buildObjectRefusal(900, 1000)).toBeUndefined();
    expect(buildObjectRefusal(1000, 1000)).toBeUndefined();
    expect(buildObjectRefusal(1000.5, 1000)).toBe("the build's object for this file is newer than the running app: rebuild and relaunch");
    expect(buildObjectRefusal(undefined, 1000)).toContain("no object for this file");
  });
});

describe("hot-reload host object check", () => {
  // `nm -m` lines as an Oppi object prints them.
  const nm = (...lines: string[]) => lines.join("\n");
  const render = "0000000000000100 (__TEXT,__text) external _$s4Oppi5UsageC6renderyyF";
  const descriptor = "0000000000002304 (__TEXT,__constg_swiftt) external [no dead strip] _$s4Oppi5UsageCMn";
  const built = nm(
    render, descriptor,
    "0000000000000200 (__TEXT,__text) non-external _$s4Oppi5UsageC6renderyyFyycfU_",
    "                 (undefined) external _$s10Foundation4DateVMa",
  );

  test("a body edit with a new private helper, closure and callee passes", () => {
    const fresh = nm(
      render, descriptor,
      "0000000000000300 (__TEXT,__text) non-external _$s4Oppi5UsageC6helper33_0123456789ABCDEF0123456789ABCDEFLLyyF",
      "0000000000000340 (__TEXT,__text) non-external _$s4Oppi5UsageC6renderyyFyycfU0_",
      "0000000000000400 (__TEXT,__text) weak private external _$sSaySiGSayxGSlsWl",
      "                 (undefined) external _$s10Foundation6LocaleV7currentACvgZ",
    );
    expect(hostObjectRefusals(built, fresh)).toEqual([]);
  });

  test("an added or removed exported declaration changes the interface; hidden and weak private symbols do not count", () => {
    const fresh = nm(
      descriptor,
      "0000000000000100 (__TEXT,__text) external _$s4Oppi5UsageC6render8animatedySb_tF",
      "0000000000000500 (__TEXT,__text) private external _$s4Oppi5UsageC6hiddenyyF",
    );
    expect(hostObjectRefusals(built, fresh, (names) => names.map((name) => name.includes("animated") ? "render(animated:)" : "render()"))).toEqual([
      "interface changed (added: render(animated:); removed: render()): make new declarations private, or rebuild and relaunch",
    ]);
  });

  test("a private or local type the build had refuses; a new one and imported C types do not", () => {
    const privateType = "0000000000007da4 (__TEXT,__constg_swiftt) non-external _$s4Oppi4ChatC7Content029_9BD0E7BC2310A386249E01C60CF7H2A7LLOMn";
    const imported = "000000000000232c (__TEXT,__constg_swiftt) non-external _$sSo21NSAttributedStringKeyaMn";
    const got = "00000000000079c8 (__DATA,__const) non-external l_got.$s4Oppi4ChatCMn";
    expect(hostObjectRefusals(nm(built, imported, got), nm(built, privateType, imported, got))).toEqual([]);
    expect(hostObjectRefusals(nm(built, privateType), nm(built, privateType))).toEqual([
      `private or local types would get a second copy (${privateType.split(" ").at(-1)}): rebuild and relaunch`,
    ]);
  });

  test("stored statics and globals refuse at any linkage; a computed static does not", () => {
    const computed = "0000000000000600 (__TEXT,__text) external _$s4Oppi5UsageC5inset12CoreGraphics7CGFloatVvgZ";
    expect(hostObjectRefusals(nm(built, computed), nm(built, computed))).toEqual([]);
    const exported = "0000000000001fb8 (__TEXT,__const) external [no dead strip] _$s4Oppi5UsageC3ems12CoreGraphics7CGFloatVvpZ";
    const local = "0000000000003000 (__DATA,__bss) non-external _$s4Oppi8installed33_0123456789ABCDEF0123456789ABCDEFLLSbvp";
    for (const storage of [exported, local]) {
      expect(hostObjectRefusals(nm(built, storage), nm(built, storage))).toEqual([
        `static or global stored values keep the value they had at launch (${storage.split(" ").at(-1)}): rebuild and relaunch`,
      ]);
    }
  });
});

describe("hot-reload stale sources", () => {
  const record = {
    "/src/A.swift": { mtimeMs: 1, size: 1, hash: "a1" },
    "/src/B.swift": { mtimeMs: 1, size: 1, hash: "b1" },
    "/src/C.swift": { mtimeMs: 1, size: 1, hash: null },
  };

  test("another source edited since the build is stale until it reloads cleanly at that content", () => {
    const current: Record<string, string> = { "/src/A.swift": "a2", "/src/B.swift": "b2", "/src/C.swift": "c1" };
    const hash = (path: string) => current[path];
    expect(staleSources(record, "/src/A.swift", hash, new Map())).toEqual(["/src/B.swift", "/src/C.swift"]);
    const reloaded = new Map([["/src/B.swift", "b2"], ["/src/C.swift", "c1"]]);
    expect(staleSources(record, "/src/A.swift", hash, reloaded)).toEqual([]);
    // Edited again after that reload: stale again.
    current["/src/B.swift"] = "b3";
    expect(staleSources(record, "/src/A.swift", hash, reloaded)).toEqual(["/src/B.swift"]);
  });

  test("a deleted source is stale", () => {
    const hash = (path: string) => (path === "/src/B.swift" ? undefined : record[path as keyof typeof record].hash ?? "c1");
    expect(staleSources(record, "/src/A.swift", hash, new Map([["/src/C.swift", "c1"]]))).toEqual(["/src/B.swift"]);
  });
});
