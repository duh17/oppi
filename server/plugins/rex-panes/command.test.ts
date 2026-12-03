import { describe, expect, test } from "bun:test";

import { shellText, shortDir, tilde, unwrap } from "./command.ts";

describe("unwrap", () => {
  test("finds the program and directory inside a login shell's cd-and-run script", () => {
    const command = [
      "bash",
      "-lc",
      'cd ~/workspace/oppi && agy --model gemini-3-pro -i "$(cat /tmp/brief-1.md)"',
    ];
    expect(unwrap(command, "/srv")).toEqual({
      argv: ["agy", "--model", "gemini-3-pro", "-i", "$(cat /tmp/brief-1.md)"],
      cwd: "~/workspace/oppi",
    });
  });

  test("reads sh -c, folded flags, env, exec, assignments and nested shells", () => {
    expect(unwrap(["sh", "-c", "exec claude --resume"]).argv).toEqual(["claude", "--resume"]);
    expect(unwrap(["/bin/zsh", "-lic", "FOO=1 env -i BAR=2 codex"]).argv).toEqual(["codex"]);
    expect(
      unwrap(["env", "TERM=xterm", "bash", "-c", "cd /a; cd b && sh -c 'cd ../c && pi'"], "/x"),
    ).toEqual({ argv: ["pi"], cwd: "/a/c" });
    expect(unwrap(["bash", "-c", 'cd "$HOME/my repo" && ./run.sh'])).toEqual({
      argv: ["./run.sh"],
      cwd: "~/my repo",
    });
  });

  test("keeps the shell when its script is shell syntax or only moves directory", () => {
    const loop = ["sh", "-c", "while [ ! -e /tmp/f ]; do sleep 1; done"];
    expect(unwrap(loop).argv).toEqual(loop);
    expect(unwrap(["bash", "-lc", "cd ~/src"], "/w")).toEqual({
      argv: ["bash", "-lc", "cd ~/src"],
      cwd: "/w",
    });
    // A script argument the shell runs as a file, not -c: nothing to unwrap.
    expect(unwrap(["bash", "deploy.sh"]).argv).toEqual(["bash", "deploy.sh"]);
    expect(unwrap([], "/w")).toEqual({ argv: [], cwd: "/w" });
  });
});

describe("a row's words", () => {
  test("show home as ~ and cut a long directory to its root and last parts", () => {
    expect(tilde("/Users/me/workspace/oppi", "/Users/me")).toBe("~/workspace/oppi");
    expect(tilde("/Users/meow/x", "/Users/me")).toBe("/Users/meow/x");
    expect(shortDir("~/workspace/oppi")).toBe("~/workspace/oppi");
    expect(shortDir("~/workspace/clients/apple/Oppi/Features/Rex/UI/Panes")).toBe(
      "~/…/apple/Oppi/Features/Rex/UI/Panes",
    );
    const one = `/${"a".repeat(60)}`;
    expect(shortDir(one)).toHaveLength(40);
    expect(shortDir(one).startsWith("…")).toBe(true);
  });

  test("quote a command's words only where a shell needs it", () => {
    expect(shellText(["bash", "-lc", "cd ~/x && it's"])).toBe(`bash -lc 'cd ~/x && it'\\''s'`);
    expect(shellText(["agy", "--model", "a/b:1"])).toBe("agy --model a/b:1");
  });
});
