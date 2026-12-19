import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { SUBPROCESS_TEST_TIMEOUT_MS } from "./sim-pool-test-support";

// Every test runs sim-slim against fake tools; see sim-pool-test-support.ts for the sizing.
setDefaultTimeout(SUBPROCESS_TEST_TIMEOUT_MS);

const scripts = import.meta.dir;
const temps: string[] = [];
afterEach(() => {
  for (const dir of temps.splice(0)) rmSync(dir, { recursive: true, force: true });
});

const restored = ["com.apple.navd", "com.apple.calaccessd", "com.apple.dataaccess.dataaccessd"];

/**
 * `slim`: the device carries the slim markers. `stillDisabled`: restored labels an older pass left
 * disabled (the rest print as enabled). `rejectEnable`: a label whose `launchctl enable` fails.
 */
function apply({ slim = true, stillDisabled = [] as string[], rejectEnable = "" } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "oppi-sim-slim-"));
  temps.push(dir);
  const trace = join(dir, "calls");
  writeFileSync(join(dir, "xcrun"), `#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$*" >> "$TRACE"
if [[ "$2" == "spawn" && "$5" == "print-disabled" && "$SLIM" == "1" ]]; then
  printf '%s\\n' '"com.apple.PosterBoard" => disabled' '"com.apple.routined" => true'
  for label in $RESTORED; do
    if [[ " $STILL_DISABLED " == *" $label "* ]]; then
      printf '"%s" => true\\n' "$label"
    else
      printf '"%s" => enabled\\n' "$label"
    fi
  done
fi
if [[ -n "$REJECT_ENABLE" && "$2" == "spawn" && "$5" == "enable" && "$6" == "system/$REJECT_ENABLE" ]]; then
  echo 'enable rejected' >&2
  exit 42
fi
`, { mode: 0o755 });
  // Exercise the shared owner with its real label file. Only xcrun effects and
  // the caller's boot-readiness hook are replaced; no simulator is launched.
  const driver = join(dir, "apply.sh");
  writeFileSync(driver, `#!/usr/bin/env bash
set -euo pipefail
die() { echo "error: $*" >&2; exit 1; }
wait_for_boot_ready_with_retries() { xcrun simctl bootstatus "$1" -b; }
source "$SLIM_SCRIPT"
slim_simulator PRIVATE
`);
  const result = spawnSync("bash", [driver], {
    encoding: "utf8",
    timeout: 20000,
    env: {
      ...process.env,
      PATH: `${dir}:${process.env.PATH}`,
      TRACE: trace,
      SLIM: slim ? "1" : "0",
      RESTORED: restored.join(" "),
      STILL_DISABLED: stillDisabled.join(" "),
      REJECT_ENABLE: rejectEnable,
      SLIM_SCRIPT: join(scripts, "sim-slim.sh"),
      SIM_SLIM_LABELS_FILE: join(scripts, "sim-pool-slim-labels.txt"),
      OPPI_SIM_SLIM: "1",
    },
  });
  return { ...result, calls: readFileSync(trace, "utf8").trim().split("\n") };
}

const enable = (label: string) => `simctl spawn PRIVATE launchctl enable system/${label}`;
const shutdown = "simctl shutdown PRIVATE";
const boot = "simctl boot PRIVATE";

describe("shared simulator slimming restored services", () => {
  for (const label of restored) {
    test(`migrates a slim device that still disables ${label} and reloads only that device`, () => {
      const result = apply({ stillDisabled: [label] });
      expect(result.status).toBe(0);
      for (const each of restored) {
        expect(result.calls).toContain(enable(each));
        expect(result.calls.indexOf(enable(each))).toBeLessThan(result.calls.indexOf(shutdown));
      }
      expect(result.calls.filter(call => call === shutdown)).toHaveLength(1);
      expect(result.calls.filter(call => call === boot)).toHaveLength(1);
      expect(result.calls.every(call => /^simctl (spawn|shutdown|boot|bootstatus) PRIVATE(?: |$)/.test(call))).toBe(true);
    });
  }

  test("fresh slimming keeps navigation, calendar, widget and live diagnostic services", () => {
    const result = apply({ slim: false });
    expect(result.status).toBe(0);
    for (const label of restored) expect(result.calls).toContain(enable(label));
    for (const label of [...restored, "com.apple.chronod", "com.apple.liveactivitiesd", "com.apple.diagnosticd"]) {
      expect(result.calls).not.toContain(`simctl spawn PRIVATE launchctl disable system/${label}`);
    }
  });

  test("already migrated devices are not mutated or rebooted", () => {
    const result = apply();
    expect(result.status).toBe(0);
    expect(result.calls).toEqual(["simctl spawn PRIVATE launchctl print-disabled system"]);
    expect(result.stderr).toContain("already slim");
  });

  test("cannot claim slimming success when a restored service fails to re-enable", () => {
    const result = apply({ stillDisabled: ["com.apple.calaccessd"], rejectEnable: "com.apple.calaccessd" });
    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain("com.apple.calaccessd");
    expect(result.calls).not.toContain(shutdown);
    expect(result.calls).not.toContain(boot);
    expect(result.stderr).not.toContain("already slim");
  });
});
