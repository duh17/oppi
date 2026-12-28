import assert from "node:assert/strict";
import { generateKeyPairSync, sign } from "node:crypto";
import fs, { chmodSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, describe, it, mock } from "node:test";
import { type Admitted, ensureIdentityMaterial, identityConfigForDataDir, type PairingEvents, pairingApprovalMessage } from "../core/oppi.js";
import { AlertStore } from "../inbox/store.ts";
import { Devices, type Phone } from "../phone/devices.ts";

const folder = mkdtempSync(join(tmpdir(), "oppi-roam-"));
after(() => rmSync(folder, { recursive: true }));

const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
const devicePublicKey = { kty, crv, x, y };
const phone = { person: "p1", name: "Ann", signIn: "s1" } as unknown as Phone;
const tokenOf = (url: string) => {
  const envelope = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  return JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString()).pairingToken as string;
};
const enrolled = (outcome: Admitted) => (outcome.kind === "enrolled" ? outcome.result : undefined);
const answer = (nonce: string) =>
  sign("sha256", Buffer.from(`oppi:refresh:v1.${nonce}`), { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");

describe("paired phones", () => {
  const devices = new Devices(folder);
  const pair = async (pairingToken: string) => enrolled(await devices.pair({ pairingToken, devicePublicKey, deviceName: "Phone" }, async () => phone));

  it("pair once with an invite, across a restart, until revoked", async () => {
    const replaced = tokenOf(devices.invite({ url: "https://pi.example:8443" }, "Pi").url);
    const token = tokenOf(devices.invite({ url: "https://pi.example:8443" }, "Pi").url);
    assert.equal(await pair(replaced), undefined);
    const paired = await pair(token);
    assert.ok(paired);
    assert.equal(await pair(token), undefined);
    assert.equal(statSync(join(folder, "devices.json")).mode & 0o777, 0o600);

    const restarted = new Devices(folder);
    assert.equal(restarted.access(paired.accessToken)?.device, paired.deviceId);
    const nonce = restarted.challenge(paired.deviceId)?.nonce ?? "";
    assert.equal(restarted.refresh({ deviceId: paired.deviceId, nonce, signature: answer("another nonce") }).ok, false);
    const next = restarted.challenge(paired.deviceId)?.nonce ?? "";
    assert.equal(restarted.refresh({ deviceId: paired.deviceId, nonce: next, signature: answer(next) }).ok, true);

    restarted.revoke(paired.deviceId);
    assert.deepEqual([restarted.access(paired.accessToken), restarted.challenge(paired.deviceId), restarted.phone(paired.deviceId)], [undefined, null, undefined]);
  });

  it("must pair again after 30 days unused", async () => {
    const devices = new Devices(folder);
    const pairingToken = tokenOf(devices.invite({ url: "https://pi.example" }, "Pi").url);
    const paired = enrolled(await devices.pair({ pairingToken, devicePublicKey, deviceName: "Phone" }, async () => phone));
    const day = 24 * 60 * 60_000;
    assert.equal(devices.unused(paired?.deviceId ?? "", Date.now() + 29 * day), false);
    assert.equal(devices.unused(paired?.deviceId ?? "", Date.now() + 31 * day), true);
    devices.revoke(paired?.deviceId ?? "");
  });

  it("are not paired when their Roam sign-in can't be made", async () => {
    const devices = new Devices(folder);
    const pairingToken = tokenOf(devices.invite({ url: "https://pi.example" }, "Pi").url);
    const failing = devices.pair({ pairingToken, devicePublicKey, deviceName: "Phone" }, () => Promise.reject(new Error("no")));
    await assert.rejects(failing, /no/);
    assert.equal(devices.bySignIn().size, 0);
    // Nor does it keep the next one waiting.
    const again = tokenOf(devices.invite({ url: "https://pi.example" }, "Pi").url);
    assert.equal((await devices.pair({ pairingToken: again, devicePublicKey, deviceName: "Phone" }, async () => phone)).kind, "enrolled");
  });

  it("refuses unreadable state or identity instead of wiping phones or regenerating keys", async () => {
    const locked = mkdtempSync(join(tmpdir(), "oppi-roam-locked-"));
    const devicesFile = join(locked, "devices.json");
    const keyFile = join(locked, "identity_ed25519");
    try {
      const first = new Devices(locked);
      const token = tokenOf(first.invite({ url: "https://pi.example" }, "Pi").url);
      const paired = enrolled(await first.pair({ pairingToken: token, devicePublicKey, deviceName: "Phone" }, async () => phone));
      assert.ok(paired);
      const beforeDevices = readFileSync(devicesFile, "utf8");
      const beforeKey = readFileSync(keyFile, "utf8");
      const beforeFingerprint = first.identity.fingerprint;

      // Locked parent folder (e.g. locked Mac / Data Protection): must throw, never wipe or regenerate.
      chmodSync(locked, 0o000);
      assert.throws(() => new Devices(locked), (error: NodeJS.ErrnoException) => error.code === "EACCES" || error.code === "EPERM");
      assert.throws(
        () => ensureIdentityMaterial(identityConfigForDataDir(locked)),
        (error: NodeJS.ErrnoException) => error.code === "EACCES" || error.code === "EPERM",
      );
      chmodSync(locked, 0o700);

      // Locked devices.json alone: must throw, never overwrite with empty state.
      chmodSync(devicesFile, 0o000);
      assert.throws(() => new Devices(locked), (error: NodeJS.ErrnoException) => error.code === "EACCES" || error.code === "EPERM");
      chmodSync(devicesFile, 0o600);

      // Locked identity key alone: must throw, never regenerate a new identity.
      chmodSync(keyFile, 0o000);
      assert.throws(
        () => ensureIdentityMaterial(identityConfigForDataDir(locked)),
        (error: NodeJS.ErrnoException) => error.code === "EACCES" || error.code === "EPERM",
      );
      chmodSync(keyFile, 0o600);

      // Once readable again, everything is intact and recovers cleanly.
      assert.equal(readFileSync(devicesFile, "utf8"), beforeDevices);
      assert.equal(readFileSync(keyFile, "utf8"), beforeKey);
      const recovered = new Devices(locked);
      assert.equal(recovered.identity.fingerprint, beforeFingerprint);
      assert.equal(recovered.phone(paired.deviceId)?.name, "Ann");

      // AlertStore must also throw on unreadable folder or file instead of resetting to empty state.
      const alertsFile = join(locked, "alerts.json");
      const alerts = new AlertStore(alertsFile);
      alerts.want("p1", "requests", { since: 123 });
      const beforeAlerts = readFileSync(alertsFile, "utf8");

      chmodSync(locked, 0o000);
      assert.throws(() => new AlertStore(alertsFile), (error: NodeJS.ErrnoException) => error.code === "EACCES" || error.code === "EPERM");
      chmodSync(locked, 0o700);

      chmodSync(alertsFile, 0o000);
      assert.throws(() => new AlertStore(alertsFile), (error: NodeJS.ErrnoException) => error.code === "EACCES" || error.code === "EPERM");
      chmodSync(alertsFile, 0o600);

      assert.equal(readFileSync(alertsFile, "utf8"), beforeAlerts);
      assert.deepEqual(new AlertStore(alertsFile).wants("p1"), { requests: { since: 123 } });
    } finally {
      chmodSync(locked, 0o700);
      try { chmodSync(devicesFile, 0o600); } catch {}
      try { chmodSync(keyFile, 0o600); } catch {}
      try { chmodSync(join(locked, "alerts.json"), 0o600); } catch {}
      rmSync(locked, { recursive: true, force: true });
    }
  });

  it("writes devices, alerts, and identity atomically with unique 0600 temp files", () => {
    const dir = mkdtempSync(join(tmpdir(), "oppi-roam-atomic-"));
    try {
      const devicesFile = join(dir, "devices.json");
      const alertsFile = join(dir, "alerts.json");
      // Pre-seed permissive fixed .tmp files to catch non-unique temp reuse preserving 0o644 mode.
      writeFileSync(`${devicesFile}.tmp`, "stale", { mode: 0o644 });
      chmodSync(`${devicesFile}.tmp`, 0o644);
      writeFileSync(`${alertsFile}.tmp`, "stale", { mode: 0o644 });
      chmodSync(`${alertsFile}.tmp`, 0o644);

      const dev = new Devices(dir);
      dev.invite({ url: "https://pi.example" }, "Pi");
      assert.equal(statSync(devicesFile).mode & 0o777, 0o600);
      assert.equal(statSync(join(dir, "identity_ed25519")).mode & 0o777, 0o600);
      assert.equal(statSync(join(dir, "identity_ed25519.pub")).mode & 0o777, 0o644);

      const store = new AlertStore(alertsFile);
      store.want("p1", "requests", { since: 42 });
      assert.equal(statSync(alertsFile).mode & 0o777, 0o600);
      assert.deepEqual(new AlertStore(alertsFile).wants("p1"), { requests: { since: 42 } });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("keeps AlertStore memory unchanged when want or register fails to write", () => {
    const dir = mkdtempSync(join(tmpdir(), "oppi-roam-alert-mem-"));
    const alertsFile = join(dir, "alerts.json");
    try {
      const store = new AlertStore(alertsFile);
      store.want("p1", "failures", { since: 10 });
      chmodSync(dir, 0o500);

      assert.throws(() => store.want("p1", "requests", { since: 20 }));
      assert.deepEqual(store.wants("p1"), { failures: { since: 10 } });

      assert.throws(() =>
        store.register(
          {
            deviceId: "dev_fail",
            keyId: "k1",
            publicKey: "pk1",
            sendToken: "osp1.r.p.fail",
            registeredAt: 1,
            events: ["blocked"],
            suites: ["ecdh-p256"],
          },
          "https://relay.example",
        ),
      );
      assert.equal(store.phone("dev_fail"), undefined);
      assert.deepEqual(store.devices, []);
      store.stop();
    } finally {
      chmodSync(dir, 0o700);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("flushes dirty AlertStore on stop() and dirty Devices on dispose(), logging failures", async () => {
    const dir = mkdtempSync(join(tmpdir(), "oppi-roam-flush-"));
    const alertsFile = join(dir, "alerts.json");
    try {
      // AlertStore: failure during stop() is logged and does not throw; writable stop() flushes immediately.
      const alertLogs: string[] = [];
      const reg = {
        deviceId: "dev_1",
        keyId: "k1",
        publicKey: "pk1",
        sendToken: "osp1.r.p.one",
        registeredAt: 1,
        events: ["blocked"],
        suites: ["ecdh-p256"],
      };
      const store1 = new AlertStore(alertsFile, (words) => void alertLogs.push(words));
      store1.register(reg, "https://relay.example");
      chmodSync(dir, 0o500);
      store1.told("dev_1", "k_fail");
      const logsBeforeStop = alertLogs.length;
      store1.stop();
      assert.ok(alertLogs.length > logsBeforeStop && alertLogs.at(-1)?.includes("saving alerts:"));

      chmodSync(dir, 0o700);
      const store2 = new AlertStore(alertsFile, (words) => void alertLogs.push(words));
      chmodSync(dir, 0o500);
      store2.told("dev_1", "k_flushed");
      chmodSync(dir, 0o700);
      store2.stop();
      assert.ok(new AlertStore(alertsFile).phone("dev_1")?.told.includes("k_flushed"));

      // Devices: failure during dispose() is logged and does not throw; writable dispose() flushes immediately.
      const devDir = mkdtempSync(join(tmpdir(), "oppi-roam-flush-dev-"));
      try {
        const devLogs: string[] = [];
        const dev1 = new Devices(devDir, { log: (words) => void devLogs.push(words) });
        const tok1 = tokenOf(dev1.invite({ url: "https://pi.example" }, "Pi").url);
        const p1 = enrolled(await dev1.pair({ pairingToken: tok1, devicePublicKey, deviceName: "Phone" }, async () => phone));
        assert.ok(p1);
        chmodSync(devDir, 0o500);
        dev1.revoke(p1.deviceId);
        const devLogsBefore = devLogs.length;
        dev1.dispose();
        assert.ok(devLogs.length > devLogsBefore && devLogs.at(-1)?.includes("saving paired devices:"));

        chmodSync(devDir, 0o700);
        const dev2 = new Devices(devDir, { log: (words) => void devLogs.push(words) });
        assert.ok(dev2.phone(p1.deviceId), "revocation did not persist while directory was read-only");
        chmodSync(devDir, 0o500);
        dev2.revoke(p1.deviceId);
        chmodSync(devDir, 0o700);
        dev2.dispose();
        assert.equal(new Devices(devDir).phone(p1.deviceId), undefined, "dispose() must flush dirty revocation");
      } finally {
        chmodSync(devDir, 0o700);
        rmSync(devDir, { recursive: true, force: true });
      }
    } finally {
      chmodSync(dir, 0o700);
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("a further device", () => {
  /** A Pi with one paired phone, whose key is the file's own, and what its app is told. */
  const home = async () => {
    const own = mkdtempSync(join(tmpdir(), "oppi-roam-"));
    after(() => rmSync(own, { recursive: true }));
    const told: string[] = [];
    const events: PairingEvents = { emitPairingApprovalRequested: () => void told.push("requested"), emitPairingApprovalSettled: (_id, outcome) => void told.push(outcome) };
    const logged: string[] = [];
    const devices = new Devices(own, { events, log: (words) => void logged.push(words) });
    const pair = (name = "iPad", key: object = other) =>
      devices.pair({ pairingToken: tokenOf(devices.invite({ url: "https://pi.example" }, "Pi").url), devicePublicKey: key, deviceName: name }, async ({ id }) => ({ ...phone, signIn: id }) as never);
    const first = enrolled(await pair("iPhone", devicePublicKey))?.deviceId ?? "";
    const wait = async (name?: string) => {
      const outcome = await pair(name);
      assert.ok(outcome.kind === "approval_required", outcome.kind);
      return outcome;
    };
    const waited = async ({ approvalId, pendingToken }: { approvalId: string; pendingToken: string }, of = devices) => (await of.waited(approvalId, pendingToken, async ({ id }) => ({ ...phone, signIn: id }) as never)).kind;
    const yes = (id: string, by = first, key = privateKey) => {
      const { keyThumbprint = "" } = devices.pairing.list().find((each) => each.id === id) ?? {};
      return devices.pairing.approve(id, by, sign("sha256", pairingApprovalMessage(id, keyThumbprint), { key, dsaEncoding: "ieee-p1363" }).toString("base64url"));
    };
    return { own, devices, told, logged, first, pair, wait, waited, yes };
  };
  const { x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  const other = { kty: "EC", crv: "P-256", x, y };

  it("waits for a yes signed by a paired one's own key", async () => {
    const { devices, told, first, wait, waited, yes } = await home();
    const waiting = await wait();
    assert.equal(await waited(waiting), "pending");
    assert.equal(yes(waiting.approvalId, first, generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey), "bad_signature");
    // The desktop's yes has a key too: its name alone is worth nothing.
    assert.equal(yes(waiting.approvalId, "desktop"), "bad_signature");
    assert.equal(await waited({ ...waiting, pendingToken: "pw_other" }), "unknown");
    assert.equal(devices.paired().length, 1);
    assert.equal(yes(waiting.approvalId), "approved");
    assert.deepEqual([await waited(waiting), await waited(waiting)], ["enrolled", "unknown"]);
    assert.deepEqual([devices.paired().length, told], [2, ["requested", "approved"]]);
  });

  it("needs an invite of this run, and waits after a restart too", async () => {
    const { own, devices } = await home();
    const before = tokenOf(devices.invite({ url: "https://pi.example" }, "Pi").url);
    const restarted = new Devices(own);
    assert.doesNotMatch(readFileSync(join(own, "devices.json"), "utf8"), /pt_/);
    const pair = async (pairingToken: string) => (await restarted.pair({ pairingToken, devicePublicKey: other, deviceName: "iPad" }, async () => phone)).kind;
    assert.deepEqual([await pair(before), await pair(tokenOf(restarted.invite({ url: "https://pi.example" }, "Pi").url))], ["invalid", "approval_required"]);
  });

  it("waits two minutes, and no longer than this run", async () => {
    mock.timers.enable({ apis: ["setTimeout", "Date"], now: Date.now() });
    try {
      const { own, devices, told, wait, waited, yes } = await home();
      const waiting = await wait();
      assert.equal(await waited(waiting, new Devices(own)), "unknown");
      mock.timers.tick(119_000);
      assert.equal(await waited(waiting), "pending");
      mock.timers.tick(2_000);
      assert.deepEqual([yes(waiting.approvalId), await waited(waiting), devices.pairing.list(), told], ["not_found", "expired", [], ["requested", "expired"]]);
    } finally {
      mock.timers.reset();
    }
  });

  it("takes its request back: a yes before or after that pairs nothing, and it no longer counts as waiting", async () => {
    const { devices, told, first, pair, wait, waited, yes } = await home();
    const [early, late] = [await wait("Early"), await wait("Late")];
    assert.equal(yes(early.approvalId), "approved");
    for (const { approvalId, pendingToken } of [early, late]) {
      assert.equal(await devices.withdraw(approvalId, "pw_other"), undefined);
      assert.equal(await devices.withdraw(approvalId, pendingToken), undefined);
    }
    assert.equal(yes(late.approvalId), "not_found");
    assert.deepEqual([await waited(early), await waited(late), devices.pairing.list()], ["expired", "expired", []]);
    assert.deepEqual([devices.paired().map(({ device }) => device), told], [[first], ["requested", "requested", "approved", "expired", "expired"]]);
    devices.revoke(first);
    assert.equal((await pair("First again")).kind, "enrolled");
  });

  it("names the phone it became when it gives up as it is let in, once its sign-in is made or has failed", async () => {
    for (const made of [true, false]) {
      const { devices, first, wait, yes } = await home();
      const waiting = await wait();
      yes(waiting.approvalId);
      const signIn = Promise.withResolvers<Phone>();
      const letIn = devices.waited(waiting.approvalId, waiting.pendingToken, () => signIn.promise).then(({ kind }) => kind, () => "failed");
      let over = false;
      const withdrawn = devices.withdraw(waiting.approvalId, waiting.pendingToken).finally(() => void (over = true));
      await new Promise((resolve) => setImmediate(resolve));
      // Told earlier, the caller would find no phone to unpair, and the sign-in would make it one after that.
      assert.equal(over, false);
      if (made) signIn.resolve({ ...phone, signIn: "late" } as never);
      else signIn.reject(new Error("no sign-in"));
      const device = await withdrawn;
      assert.ok(device && device !== first);
      assert.deepEqual([await letIn, devices.phone(device)?.signIn], made ? ["enrolled", "late"] : ["failed", undefined]);
      devices.revoke(device);
      assert.deepEqual(devices.paired().map(({ device }) => device), [first]);
    }
  });

  it("is let in from the desktop, unless declined there or its yes came from a phone unpaired since", async () => {
    const { devices, first, wait, waited, yes } = await home();
    const [allowed, refused] = [await wait("Allowed"), await wait("Refused")];
    const at = (id: string) => devices.pairing.list().find((each) => each.id === id)!;
    devices.pairing.deny(refused.approvalId, "desktop");
    devices.approveAtDesktop(at(allowed.approvalId));
    assert.deepEqual([await waited(allowed), await waited(refused)], ["enrolled", "denied"]);
    const late = await wait("Late");
    assert.equal(yes(late.approvalId), "approved");
    devices.revoke(first);
    assert.equal(await waited(late), "expired");
  });

  it("is let in from the desktop also when the last phone, a lost one, is unpaired before or after the yes", async () => {
    for (const lostFirst of [true, false]) {
      const { devices, first, wait, waited } = await home();
      const waiting = await wait();
      const [approval] = devices.pairing.list();
      if (lostFirst) devices.revoke(first);
      devices.approveAtDesktop(approval!);
      if (!lostFirst) devices.revoke(first);
      assert.equal(await waited(waiting), "enrolled", `lost first: ${lostFirst}`);
    }
  });

  it("leaves the next one the first again once nobody is paired or waits", async () => {
    const { devices, first, wait, waited, pair } = await home();
    const waiting = await wait();
    devices.revoke(first);
    // Nobody slips in as the first beside one that waits.
    assert.equal((await pair("Another")).kind, "approval_required");
    for (const { id } of devices.pairing.list()) devices.pairing.deny(id, "desktop");
    assert.equal(await waited(waiting), "denied");
    assert.equal((await pair("First again")).kind, "enrolled");
  });

  it("says so when a yes at the desktop comes too late", async () => {
    const { devices, logged, wait, yes } = await home();
    const { approvalId } = await wait();
    const [approval] = devices.pairing.list();
    yes(approvalId);
    devices.approveAtDesktop(approval!);
    assert.deepEqual(logged.filter((words) => /desktop/.test(words)), ["a yes at the desktop came to nothing: not_found"]);
  });

  it("shortens device ids written to Roam's log", async () => {
    const { devices, logged, first, wait, waited, yes } = await home();
    const waiting = await wait("Tablet");
    assert.equal(yes(waiting.approvalId), "approved");
    assert.equal(await waited(waiting), "enrolled");
    const second = devices.lately().at(-1)!.device;
    assert.ok(first.length > 10 && second.length > 10);
    const enrolledLogs = logged.filter((line) => line.startsWith("auth.device_enrolled "));
    assert.ok(enrolledLogs.length >= 2);
    for (const line of enrolledLogs) {
      assert.ok(!line.includes(first), `full first device id leaked: ${line}`);
      assert.ok(!line.includes(second), `full second device id leaked: ${line}`);
    }
    assert.ok(enrolledLogs.some((line) => line.includes(first.slice(0, 10)) && line.includes(second.slice(0, 10))));
  });

  it("has a name that can't end its own quotes, and one that shows", async () => {
    const { devices, wait } = await home();
    const names = ["iPad” with this Pi? 100.64.0.7 “", "“”", "\u200b\u200f\u3164", "👩‍👩‍👧"];
    for (const name of names) await wait(name);
    assert.deepEqual(devices.pairing.list().map(({ deviceName }) => deviceName), ["iPad with this Pi? 100.64.0.7", "Device", "Device", "👩‍👩‍👧"]);
  });

  it("is told of by alerts only when paired since there are such alerts", async () => {
    mock.timers.enable({ apis: ["Date"], now: Date.now() });
    try {
      const { own, devices, first, wait, waited, yes } = await home();
      const pair = async (of: Devices, name: string) => {
        mock.timers.tick(1000);
        const waiting = await wait(name);
        yes(waiting.approvalId);
        await waited(waiting);
        return of.newly().map((each) => each.name);
      };
      assert.deepEqual(await pair(devices, "iPad"), ["iPad"]);
      // Unpaired, and after a restart, it is still to be told of.
      devices.revoke(devices.lately().at(-1)!.device);
      mock.timers.tick(1000);
      assert.deepEqual(new Devices(own).newly().map(({ name }) => name), ["iPad"]);
      // The file as the version before left it.
      const file = join(own, "devices.json");
      const { alertsFrom: _none, noticesFrom: _nor, ...before } = JSON.parse(readFileSync(file, "utf8"));
      writeFileSync(file, JSON.stringify(before));
      mock.timers.tick(1000);
      const updated = new Devices(own);
      assert.deepEqual([updated.newly(), updated.unseen(first).map(({ name }) => name)], [[], ["iPad"]]);
      // Nor does Roam's Inbox tell of those now.
      assert.ok(updated.paired().length > 0 && updated.paired().every(({ fresh }) => !fresh));
    } finally {
      mock.timers.reset();
    }
  });

  it("is not lost to a start that failed before", async () => {
    const { own, devices } = await home();
    devices.invite({ url: "https://pi.example" }, "Pi");
    const file = join(own, "devices.json");
    // As the version before left it, so that the start has to save.
    const { noticesFrom: _none, ...before } = JSON.parse(readFileSync(file, "utf8"));
    writeFileSync(file, JSON.stringify(before));
    mock.timers.enable({ apis: ["setTimeout"] });
    const full = mock.method(fs, "renameSync", () => { throw new Error("no space left"); });
    syncBuiltinESMExports();
    try {
      assert.throws(() => new Devices(own), /no space left/);
      full.mock.restore();
      syncBuiltinESMExports();
      const newer = JSON.stringify({ ...before, auth: {}, phones: {} });
      writeFileSync(file, newer);
      mock.timers.tick(60_000);
      assert.equal(readFileSync(file, "utf8"), newer);
    } finally {
      full.mock.restore();
      syncBuiltinESMExports();
      mock.timers.reset();
    }
  });

  it("is news to each phone paired before it, until that one saw it", async () => {
    mock.timers.enable({ apis: ["Date"], now: Date.now() });
    try {
      const { devices, first, wait, waited, yes } = await home();
      const names = (id: string) => devices.unseen(id).map(({ name }) => name);
      const pair = async (name: string) => {
        mock.timers.tick(1000);
        const waiting = await wait(name);
        yes(waiting.approvalId);
        await waited(waiting);
        return devices.lately().at(-1)!;
      };
      const second = await pair("iPad");
      const third = await pair("Stranger");
      assert.deepEqual([names(first), names(second.device), names(third.device)], [["iPad", "Stranger"], ["Stranger"], []]);
      // Seen up to the iPad: what came later stays. Unpaired, it is still news.
      devices.see(first, second.at);
      devices.revoke(third.device);
      assert.deepEqual([names(first), names(second.device)], [["Stranger"], ["Stranger"]]);
      // One phone's OK is not the other's.
      devices.see(first, third.at);
      assert.deepEqual([names(first), names(second.device)], [[], ["Stranger"]]);
    } finally {
      mock.timers.reset();
    }
  });
});
