import { describe, expect, test } from "bun:test";

import { harnessOf } from "./harness.ts";

describe("harnessOf", () => {
  test("a harness installed as a node script resolves by its script path, not `node`", () => {
    const node = { name: "node", path: "/opt/homebrew/Cellar/node/25.0.0/bin/node", argv0: "node" };
    expect(
      harnessOf({
        command: [],
        processes: [
          {
            ...node,
            script:
              "/opt/homebrew/lib/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js",
          },
        ],
      }),
    ).toBe("pi");
    expect(
      harnessOf({
        command: [],
        processes: [
          { ...node, script: "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js" },
        ],
      }),
    ).toBe("codex");
    expect(
      harnessOf({
        command: [],
        processes: [
          { ...node, script: "/usr/local/lib/node_modules/@github/copilot/npm-loader.js" },
        ],
      }),
    ).toBe("copilot");
    expect(
      harnessOf({
        command: [],
        processes: [{ ...node, script: "/usr/local/lib/node_modules/@kilocode/cli/dist/index.js" }],
      }),
    ).toBe("kilo");
  });

  test("a native harness resolves by its executable's name, a symlinked one by its link", () => {
    expect(
      harnessOf({
        command: [],
        processes: [
          {
            name: "2.1.335",
            path: "/Users/someone/.local/share/claude/versions/2.1.335",
            invoked_path: "/Users/someone/.local/bin/claude",
            argv0: "claude",
          },
        ],
      }),
    ).toBe("claude");
    expect(harnessOf({ command: [], processes: [{ name: "agy" }] })).toBe("agy");
    expect(harnessOf({ command: [], processes: [{ name: "cursor-agent" }] })).toBe("cursor-agent");
    expect(harnessOf({ command: [], processes: [{ name: "kilo" }] })).toBe("kilo");
    expect(harnessOf({ command: [], processes: [{ name: "kilocode" }] })).toBe("kilo");
  });

  test("a tool a harness runs in the foreground still shows the harness above it", () => {
    expect(
      harnessOf({
        command: ["zsh"],
        processes: [{ name: "vim" }, { name: "zsh" }, { name: "herdr" }, { name: "zsh" }],
      }),
    ).toBe("herdr");
  });

  test("the running process wins over the command the pane started with", () => {
    // A shell pane in which the person started claude, then left it.
    expect(harnessOf({ command: [], processes: [{ name: "claude" }, { name: "zsh" }] })).toBe(
      "claude",
    );
    expect(harnessOf({ command: [], processes: [{ name: "zsh", argv0: "-zsh" }] })).toBe("shell");
    // A program the plugin started as claude that runs something else in the foreground now.
    expect(harnessOf({ command: ["claude"], processes: [{ name: "zsh" }] })).toBe("claude");
  });

  test("an app a program reported before it exited does not outlast it", () => {
    // Rex keeps opencode's status record after it exits back to the shell.
    expect(
      harnessOf({ command: [], app: "opencode", processes: [{ name: "zsh", argv0: "-zsh" }] }),
    ).toBe("shell");
    expect(
      harnessOf({ command: [], app: "opencode", processes: [{ name: "htop" }] }),
    ).toBeUndefined();
  });

  test("without process facts, the program's own app and then the command decide", () => {
    expect(harnessOf({ command: ["bash"], app: "opencode" })).toBe("opencode");
    expect(harnessOf({ command: ["/opt/homebrew/bin/gemini", "--yolo"] })).toBe("gemini");
    expect(harnessOf({ command: [] })).toBe("shell");
    expect(harnessOf({ command: ["/bin/fish"] })).toBe("shell");
  });

  test("an unknown program is no harness and no shell", () => {
    expect(harnessOf({ command: ["htop"] })).toBeUndefined();
    expect(
      harnessOf({ command: [], processes: [{ name: "python3.14", script: "/srv/job.py" }] }),
    ).toBeUndefined();
    // A name that only contains a harness's name is not it.
    expect(harnessOf({ command: ["pip"] })).toBeUndefined();
    expect(harnessOf({ command: ["claudette"] })).toBeUndefined();
  });
});
