/**
 * install.sh's Linux lingering decision, run end to end through the real script
 * with a fake Linux host (uname, systemctl, loginctl, npm, and the oppi CLI).
 * Running over SSH with no other local session must fail; every other
 * lingering-off case warns with the same command; lingering already on passes.
 */
import { execFileSync, spawn } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { describe, expect, it } from "vitest";

const INSTALL = resolve(__dirname, "../../install.sh");

interface Session {
  id: string;
  remote: "yes" | "no";
  type: "tty" | "x11" | "wayland" | "seat";
}

interface Scenario {
  name: string;
  ssh: boolean;
  linger: "yes" | "no";
  sessions: Session[];
  expected: "ok" | "warn" | "fail";
}

const USER = execFileSync("id", ["-un"], { encoding: "utf8" }).trim();
const UID = process.getuid?.() ?? 1000;
const HOME_SESSION: Session = { id: "1", remote: "no", type: "tty" };

function write(path: string, content: string): void {
  writeFileSync(path, content, { mode: 0o755 });
}

function loginctlScript(linger: string, sessions: Session[]): string {
  const list = sessions
    .map((session) => `'${session.id} ${UID} ${USER} - ${session.id} user - -'`)
    .join(" ");
  const props = sessions
    .map(
      (session) =>
        `    ${session.id}) printf 'Remote=${session.remote}\\nType=${session.type}\\nState=active\\nActive=yes\\n' ;;`,
    )
    .join("\n");
  return `#!/bin/sh
case "$1" in
  show-user) printf '%s\\n' '${linger}' ;;
  list-sessions) printf '%s\\n' ${list} ;;
  show-session)
    case "$2" in
${props}
    esac
    ;;
esac
exit 0
`;
}

/** A fake Linux host with a fake oppi package, so the installer reaches install_service. */
function fakeHost(scenario: Scenario, port: number): { root: string; env: NodeJS.ProcessEnv } {
  const root = mkdtempSync(join(tmpdir(), "oppi-install-linger-"));
  const bin = join(root, "bin");
  const pkg = join(root, "package");
  mkdirSync(bin);
  mkdirSync(join(pkg, "dist", "src"), { recursive: true });

  // The full suite runs under Bun, whose process.execPath is not a Node 22
  // runtime for the installer; resolve the real node binary instead.
  const nodePath = execFileSync("node", ["-p", "process.execPath"], { encoding: "utf8" }).trim();
  symlinkSync(nodePath, join(bin, "node"));
  write(
    join(bin, "uname"),
    `#!/bin/sh
case "$1" in
  -s) echo Linux ;;
  -m) echo x86_64 ;;
  *) echo Linux ;;
esac
`,
  );
  write(join(bin, "systemctl"), "#!/bin/sh\nexit 0\n");
  write(join(bin, "loginctl"), loginctlScript(scenario.linger, scenario.sessions));
  // install.sh adopts the login shell's PATH; this fake shell answers that probe.
  write(join(bin, "fakeshell"), `#!/bin/sh\nprintf '\\nOPPI_PATH=%s\\n' "$FAKE_LOGIN_PATH"\n`);

  write(
    join(bin, "npm"),
    `#!/bin/sh
if [ "$1" = "view" ]; then
  printf '%s\\n' '"0.59.0"'
  exit 0
fi
if [ "$1" = "install" ]; then
  shift
  prefix=
  while [ $# -gt 0 ]; do
    case "$1" in
      --prefix) prefix=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  mkdir -p "$prefix/lib/node_modules/oppi-server/dist/src"
  cp "$FAKE_PACKAGE_DIR/package.json" "$prefix/lib/node_modules/oppi-server/package.json"
  cp "$FAKE_PACKAGE_DIR/dist/src/cli.js" "$prefix/lib/node_modules/oppi-server/dist/src/cli.js"
  exit 0
fi
exit 0
`,
  );

  writeFileSync(
    join(pkg, "package.json"),
    JSON.stringify({ name: "oppi-server", version: "0.59.0" }),
  );
  write(
    join(pkg, "dist", "src", "cli.js"),
    `#!/usr/bin/env node
const args = process.argv.slice(2);
if (args.includes("--version")) {
  process.stdout.write("oppi-server 0.59.0\\n");
} else if (args[0] === "server" && args[1] === "install") {
  // The service install itself is covered by the CLI suite; this harness owns the linger branch.
} else if (args[0] === "server" && args[1] === "status") {
  process.stdout.write(JSON.stringify({ ok: true, data: { service: { pid: process.pid } } }));
} else if (args[0] === "status") {
  process.stdout.write(
    JSON.stringify({
      ok: true,
      data: {
        status: {
          paired: false,
          pairingInvitePending: false,
          server: { port: Number(process.env.FAKE_PORT), transport: "https" },
        },
      },
    }),
  );
}
process.exit(0);
`,
  );
  // The binary is invoked as `node cli.js`; the shebang is not needed.
  chmodSync(join(pkg, "dist", "src", "cli.js"), 0o644);

  const env: NodeJS.ProcessEnv = {
    HOME: root,
    PATH: `${bin}:/usr/bin:/bin:/usr/sbin:/sbin`,
    SHELL: join(bin, "fakeshell"),
    FAKE_LOGIN_PATH: `${bin}:/usr/bin:/bin:/usr/sbin:/sbin`,
    FAKE_PACKAGE_DIR: pkg,
    FAKE_PORT: String(port),
    XDG_SESSION_ID: "1",
    TMPDIR: root,
  };
  // A clean env, so a developer's own SSH session cannot decide the branch.
  if (scenario.ssh) {
    env.SSH_CONNECTION = "203.0.113.5 50000 192.0.2.10 22";
    env.SSH_TTY = "/dev/pts/0";
  }
  return { root, env };
}

async function freePort(): Promise<number> {
  const { createServer } = await import("node:net");
  return await new Promise((resolvePort, reject) => {
    const server = createServer();
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      if (!address || typeof address === "string") {
        server.close(() => reject(new Error("no free port")));
        return;
      }
      const port = address.port;
      server.close((error) => (error ? reject(error) : resolvePort(port)));
    });
  });
}

async function runInstaller(
  env: NodeJS.ProcessEnv,
  fails: boolean,
): Promise<{ output: string; exitCode: number | null; serviceLine?: string }> {
  return await new Promise((resolveRun, rejectRun) => {
    const child = spawn("/bin/sh", [INSTALL, "--non-interactive", "--no-profile"], {
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let output = "";
    let serviceLine: string | undefined;
    const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
    const capture = (chunk: string): void => {
      output += chunk;
      if (serviceLine) return;
      serviceLine = output
        .split("\n")
        .find((line) => /^oppi-install: step=service status=(ok|warn|skip|fail) /.test(line));
      // The service line ends this test; kill before the 90 s start wait.
      if (serviceLine && !fails) child.kill("SIGKILL");
    };
    child.stdout.setEncoding("utf8").on("data", capture);
    child.stderr.setEncoding("utf8").on("data", capture);
    child.once("error", (error) => {
      clearTimeout(timer);
      rejectRun(error);
    });
    child.once("close", (code) => {
      clearTimeout(timer);
      resolveRun({ output, exitCode: code, serviceLine });
    });
  });
}

const scenarios: Scenario[] = [
  {
    name: "SSH-only install fails when lingering cannot be turned on",
    ssh: true,
    linger: "no",
    sessions: [{ id: "1", remote: "yes", type: "tty" }],
    expected: "fail",
  },
  {
    name: "SSH install with an active local graphical session warns",
    ssh: true,
    linger: "no",
    sessions: [
      { id: "1", remote: "yes", type: "tty" },
      { id: "2", remote: "no", type: "x11" },
    ],
    expected: "warn",
  },
  {
    name: "local install warns",
    ssh: false,
    linger: "no",
    sessions: [HOME_SESSION],
    expected: "warn",
  },
  {
    name: "lingering already on passes",
    ssh: true,
    linger: "yes",
    sessions: [{ id: "1", remote: "yes", type: "tty" }],
    expected: "ok",
  },
];

describe("install.sh Linux lingering", () => {
  it.each(scenarios)(
    "$name",
    async (scenario) => {
      const port = await freePort();
      const { root, env } = fakeHost(scenario, port);
      try {
        const result = await runInstaller(env, scenario.expected === "fail");
        expect(result.serviceLine).toContain(`status=${scenario.expected}`);
        const linger = ["sudo loginctl enable-linger", USER].join(" ");
        if (scenario.expected === "fail") {
          expect(result.exitCode).toBe(1);
          expect(result.output).toContain("error code=service");
          expect(result.output).toContain(linger);
        } else if (scenario.expected === "warn") {
          expect(result.output).toContain(linger);
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    90_000,
  );
});
