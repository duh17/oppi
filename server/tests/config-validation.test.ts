import { describe, it, expect, beforeEach, afterEach } from "vitest";
import { generateKeyPairSync } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { AuthModule } from "../src/auth-module.js";
import { createSttProvider } from "../src/create-stt-provider.js";
import { Storage } from "../src/storage.js";
import { ConfigStore } from "../src/storage/config-store.js";
import { readConfigSetting } from "../src/settings/config-settings.js";

describe("Storage config validation", () => {
  let dir: string;

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "oppi-server-config-test-"));
  });

  afterEach(() => {
    rmSync(dir, { recursive: true, force: true });
  });

  it("accepts default config", () => {
    const raw = Storage.getDefaultConfig(dir);
    const result = Storage.validateConfig(raw, dir, true);

    expect(result.valid).toBe(true);
    expect(result.errors).toHaveLength(0);
    // A new server's bare session is plain Pi: no built-in feature is switched on.
    expect(result.config?.experimental).toBeUndefined();
    expect(result.config?.maxSessionsPerWorkspace).toBe(100);
    expect(result.config?.maxSessionsGlobal).toBe(200);
    expect(result.config?.runtimePathEntries?.length).toBeGreaterThan(0);
    expect(result.config?.oppiDocsPrompt?.enabled).toBe(false);
    expect(result.config?.oppiCliPrompt?.enabled).toBe(false);
    // New configs leave TLS undecided; first `init`/`serve`/`pair` chooses it.
    expect(result.config?.tls?.mode).toBe("disabled");
    expect(result.config?.images?.autoResize).toBe(true);
  });

  it.each([true, false])("validates the opt-in durable boolean %s", (serverDurable) => {
    const result = Storage.validateConfig(
      { ...Storage.getDefaultConfig(dir), experimental: { serverDurable } },
      dir,
      true,
    );
    expect(result.valid).toBe(true);
    expect(result.config?.experimental?.serverDurable).toBe(serverDurable);
    expect(Storage.getDefaultConfig(dir).experimental?.serverDurable ?? false).toBe(false);
  });

  it.each(["true", 1, null, {}])("rejects malformed durable flag %j", (serverDurable) => {
    const result = Storage.validateConfig(
      { ...Storage.getDefaultConfig(dir), experimental: { serverDurable } },
      dir,
      true,
    );
    expect(result.valid).toBe(false);
    expect(result.errors).toContain("config.experimental.serverDurable: expected boolean");
  });

  it.each([true, false, "true"])(
    "loads a config.json whose experimental block names credentialVault (%j) as an unknown key",
    (credentialVault) => {
      const configPath = join(dir, "config.json");
      writeFileSync(
        configPath,
        JSON.stringify({
          token: "sk_legacy",
          tls: { mode: "disabled" },
          experimental: { serverDurable: true, credentialVault },
        }),
      );

      const store = new ConfigStore(dir);

      expect(store.getConfig().experimental?.serverDurable).toBe(true);
      expect(store.getConfig().experimental).not.toHaveProperty("credentialVault");
    },
  );

  it("reads the durable-only profile, and rejects a profile it does not know", () => {
    const valid = Storage.validateConfig(
      { ...Storage.getDefaultConfig(dir), profile: "durable-only" },
      dir,
      true,
    );
    expect(valid.valid).toBe(true);
    expect(valid.config?.profile).toBe("durable-only");
    expect(Storage.getDefaultConfig(dir).profile).toBeUndefined();

    // `oppi config validate` names a misspelled profile, which the server would otherwise ignore.
    const misspelled = Storage.validateConfig(
      { ...Storage.getDefaultConfig(dir), profile: "durable_only" },
      dir,
      false,
    );
    expect(misspelled.valid).toBe(false);
    expect(misspelled.errors).toContain("config.profile: expected one of durable-only");
  });

  it("backfills self-signed TLS for a paired config that predates the tls key", () => {
    const { tls: _tls, ...legacy } = Storage.getDefaultConfig(dir);
    const paired = Storage.validateConfig({ ...legacy, token: "sk_legacy" }, dir, false);
    expect(paired.valid).toBe(true);
    expect(paired.config?.tls?.mode).toBe("self-signed");

    // Never served: no token, so the first serve/pair/init still decides.
    const unpaired = Storage.validateConfig(legacy, dir, false);
    expect(unpaired.config?.tls?.mode).toBe("disabled");
  });

  it("rejects unknown top-level keys in strict mode", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      unknownKey: 123,
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(false);
    expect(result.errors.some((e) => e.includes("config.unknownKey: unknown key"))).toBe(true);
  });

  it.each([
    { mode: "bogus" },
    { mode: "self-signed", certPath: "" },
    { mode: "disabled", certPath: "", allowInsecureNetworkHttp: true },
  ])(
    "preserves an invalid tls block across unrelated writes until tls is fixed: %j",
    (invalidTls) => {
      const configPath = join(dir, "config.json");
      writeFileSync(configPath, JSON.stringify({ token: "sk_invalid_tls", tls: invalidTls }));

      const store = new ConfigStore(dir);
      expect(store.getConfig().tls).toEqual({ mode: "disabled" });
      store.mutate(() => ({ maxSessionsGlobal: 7 }));
      const persisted = JSON.parse(readFileSync(configPath, "utf8"));
      expect(persisted.tls).toEqual(invalidTls);
      expect(persisted.maxSessionsGlobal).toBe(7);

      const reloaded = new ConfigStore(dir);
      expect(reloaded.getConfig().tls).toEqual({ mode: "disabled" });
      expect(reloaded.describeInvalidTlsConfig()).toContain("config.tls");
      reloaded.mutate(() => ({ tls: { mode: "self-signed" } }));
      expect(JSON.parse(readFileSync(configPath, "utf8")).tls).toEqual({ mode: "self-signed" });
      expect(reloaded.describeInvalidTlsConfig()).toBeNull();
      expect(new ConfigStore(dir).describeInvalidTlsConfig()).toBeNull();
    },
  );

  it("accepts tls self-signed config", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      tls: {
        mode: "self-signed",
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.tls?.mode).toBe("self-signed");
  });

  it("accepts tls tailscale config without explicit paths", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      tls: {
        mode: "tailscale",
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.tls?.mode).toBe("tailscale");
  });

  it("accepts explicit insecure network HTTP escape hatch", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      tls: {
        mode: "disabled",
        allowInsecureNetworkHttp: true,
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.tls?.allowInsecureNetworkHttp).toBe(true);
  });

  it("requires certPath/keyPath for tls manual mode", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      tls: {
        mode: "manual",
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(false);
    expect(
      result.errors.some((e) => e.includes("config.tls.certPath: required when mode=manual")),
    ).toBe(true);
    expect(
      result.errors.some((e) => e.includes("config.tls.keyPath: required when mode=manual")),
    ).toBe(true);
  });

  it("backfills defaults for minimal config in non-strict normalization", () => {
    const minimalConfig = {
      port: 7749,
      host: "0.0.0.0",
      dataDir: dir,
      sessionIdleTimeoutMs: 600_000,
      maxSessionsPerWorkspace: 3,
      maxSessionsGlobal: 5,
    };

    const result = Storage.validateConfig(minimalConfig, dir, false);
    expect(result.valid).toBe(true);
    expect(result.errors).toHaveLength(0);
    expect(result.config?.runtimePathEntries?.length).toBeGreaterThan(0);
  });

  it("keeps the built-in features a config from before minimal defaults had on, background jobs included, once", () => {
    const before = {
      ...Storage.getDefaultConfig(dir),
      configVersion: 2,
      experimental: {
        durableExtensions: { disabled: ["sql-explorer"], enabled: ["cached-compaction"] },
      },
    };
    const migrated = Storage.validateConfig(before, dir, true).config;
    // The owner had turned the SQL explorer off: it stays out of `enabled`, its one list from now
    // on, so its `disabled` entry goes. Background jobs was on like the rest, so it is kept.
    expect(migrated?.experimental?.durableExtensions).toEqual({
      disabled: [],
      enabled: ["cached-compaction", "ask", "background-jobs", "oppi.sessions"],
    });
    // Once: a version-3 config that turned one of them off again keeps it off.
    const later = {
      ...migrated,
      experimental: { durableExtensions: { enabled: ["ask"] } },
    };
    expect(Storage.validateConfig(later, dir, true).config?.experimental).toEqual({
      durableExtensions: { enabled: ["ask"] },
    });
  });

  it("keeps background jobs off for a config whose owner had turned it off, where a new config starts with it off", () => {
    // A new config keeps no formerly-default extension: `background-jobs` off means `bash` is Pi's.
    const fresh = Storage.validateConfig(Storage.getDefaultConfig(dir), dir, true).config;
    expect(fresh?.experimental?.durableExtensions).toBeUndefined();
    // Upgrading, the rest of the formerly-default extensions are kept as before, and background
    // jobs stays off.
    const before = {
      ...fresh,
      configVersion: 2,
      experimental: { durableExtensions: { disabled: ["background-jobs"] } },
    };
    expect(
      Storage.validateConfig(before, dir, true).config?.experimental?.durableExtensions,
    ).toEqual({
      disabled: [],
      enabled: ["ask", "oppi.sessions", "sql-explorer"],
    });
  });

  it("validates durableExtensions crashDisabled and pluginExtensions records", () => {
    const valid = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        experimental: {
          durableExtensions: {
            ownerOff: ["live-browser"],
            crashDisabled: {
              "live-browser": {
                crashedAt: "2026-12-11T05:00:00.000Z",
                message: "boom",
                path: "/agent/plugins/live-browser/server.ts",
                extension: "browser_live_view",
              },
            },
            pluginExtensions: {
              "live-browser": "browser_live_view",
            },
          },
        },
      },
      dir,
      true,
    );
    expect(valid.valid).toBe(true);
    expect(valid.config?.experimental?.durableExtensions).toEqual({
      ownerOff: ["live-browser"],
      crashDisabled: {
        "live-browser": {
          crashedAt: "2026-12-11T05:00:00.000Z",
          message: "boom",
          path: "/agent/plugins/live-browser/server.ts",
          extension: "browser_live_view",
        },
      },
      pluginExtensions: {
        "live-browser": "browser_live_view",
      },
    });

    const invalidCrash = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        experimental: {
          durableExtensions: {
            crashDisabled: { "live-browser": { crashedAt: 123, message: "boom" } },
          },
        },
      },
      dir,
      true,
    );
    expect(invalidCrash.valid).toBe(false);

    const invalidMap = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        experimental: {
          durableExtensions: {
            pluginExtensions: { "live-browser": "" },
          },
        },
      },
      dir,
      true,
    );
    expect(invalidMap.valid).toBe(false);
  });

  it("starts every config classic until it sets durable on", () => {
    const durableOn = (config: unknown) =>
      readConfigSetting(Storage.validateConfig(config, dir, true).config!, "durableSessions")
        .enabled;
    const fresh = Storage.getDefaultConfig(dir);
    expect(durableOn(fresh)).toBe(false);
    expect(durableOn({ ...fresh, experimental: { serverDurable: true } })).toBe(true);
    expect(durableOn({ ...fresh, experimental: { serverDurable: false } })).toBe(false);
    // A config from an older version reads the same: unset is off, and nothing is written for it.
    const older = Storage.validateConfig({ ...fresh, configVersion: 3 }, dir, true).config!;
    expect(older.experimental?.serverDurable).toBeUndefined();
    expect(durableOn(older)).toBe(false);
    expect(durableOn({ ...fresh, configVersion: 3, experimental: { serverDurable: true } })).toBe(
      true,
    );
  });

  it("rejects unknown top-level keys in strict mode", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      unknownField: "bad",
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(false);
    expect(result.errors.some((e) => e.includes("config.unknownField: unknown key"))).toBe(true);
  });

  it("warns and ignores unknown top-level keys in non-strict mode", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      obsoleteField: true,
      extraConfig: { enabled: true },
    };

    const result = Storage.validateConfig(raw, dir, false);
    expect(result.valid).toBe(true);
    expect(result.config).not.toHaveProperty("obsoleteField");
    expect(result.config).not.toHaveProperty("extraConfig");
    expect(result.warnings).toContain("config: ignored 2 unknown top-level keys");
  });

  it("drops obsolete device tokens, migration mode, and keyless device records on load", () => {
    const result = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        authDeviceTokens: ["dt_obsolete"],
        authMigrationMode: "compat",
        authDevices: [
          {
            id: "dev_old",
            name: "Old phone",
            scope: "device",
            createdAt: 1,
            legacyTokenHash: "sha256:old",
          },
        ],
      },
      dir,
      false,
    );
    expect(result.valid).toBe(true);
    expect(result.config).not.toHaveProperty("authDeviceTokens");
    expect(result.config).not.toHaveProperty("authMigrationMode");
    expect(result.config?.authDevices).toEqual([]);
  });

  it("drops old auth metadata without invalidating an existing device-key pairing", () => {
    const storage = new Storage(dir);
    const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const enrollment = storage.enrollViaPairing(storage.issuePairingToken(), {
      publicKey: publicKey.export({ format: "jwk" }),
      name: "Paired phone",
    });
    if (!enrollment) throw new Error("pairing failed");
    const raw = JSON.parse(readFileSync(storage.getConfigPath(), "utf8"));
    raw.authDeviceTokens = ["dt_obsolete"];
    raw.authMigrationMode = "compat";
    raw.authDevices[0].legacyTokenHash = "sha256:obsolete";
    writeFileSync(storage.getConfigPath(), JSON.stringify(raw));

    const reopened = new Storage(dir);
    expect(reopened.validateAccessToken(enrollment.accessToken).ok).toBe(true);
    expect(reopened.validateAccessToken("dt_obsolete").ok).toBe(false);
    expect(reopened.listDevices()).toHaveLength(1);
    expect(reopened.listDevices()[0]).not.toHaveProperty("legacyTokenHash");
    const persisted = JSON.parse(readFileSync(storage.getConfigPath(), "utf8"));
    expect(persisted).not.toHaveProperty("authDeviceTokens");
    expect(persisted).not.toHaveProperty("authMigrationMode");
    expect(persisted.authDevices[0]).not.toHaveProperty("legacyTokenHash");
  });

  it("keeps pairing metadata and the invite origin across a reload", () => {
    const storage = new Storage(dir);
    const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const token = storage.issuePairingToken(90_000, {
      method: "tailscale",
      source: "alex@example.com",
    });
    storage.enrollViaPairing(token, { publicKey: publicKey.export({ format: "jwk" }) });
    const next = storage.issuePairingToken(600_000);

    const reopened = new Storage(dir);
    expect(reopened.listDevices()[0]?.pairing).toEqual({
      method: "tailscale",
      source: "alex@example.com",
    });
    expect(reopened.getConfig().pairingToken).toBe(next);
    expect(reopened.getConfig().pairingTokenOrigin).toEqual({ method: "invite", ttlMs: 600_000 });

    reopened.clearPairingToken();
    expect(JSON.parse(readFileSync(reopened.getConfigPath(), "utf8"))).not.toHaveProperty(
      "pairingTokenOrigin",
    );
  });

  it.each([null, "module.mjs", [], 1])(
    "fails closed when auth is %j instead of an object",
    async (auth) => {
      const result = Storage.validateConfig({ ...Storage.getDefaultConfig(dir), auth }, dir, false);
      expect(result.errors).toEqual(["config.auth: expected object"]);
      expect(result.config?.auth?.tailscalePairing).toBe(false);
      // The configured module cannot load, so every network request answers 503.
      const authModule = new AuthModule(result.config?.auth?.module);
      await authModule.load();
      expect(
        await authModule.gate({ transport: "http", method: "GET", path: "/health", headers: {} }),
      ).toEqual({ allow: false, status: 503, error: "auth_module_unavailable" });
    },
  );

  it("fails safe on malformed auth config instead of dropping it", () => {
    const result = Storage.validateConfig(
      { ...Storage.getDefaultConfig(dir), auth: { tailscalePairing: "no", module: 42 } },
      dir,
      false,
    );
    expect(result.errors).toEqual([
      "config.auth.tailscalePairing: expected boolean",
      "config.auth.module: expected absolute path string",
    ]);
    // Tailscale pairing turns off, and the module stays configured so the server refuses it.
    expect(result.config?.auth).toEqual({ tailscalePairing: false, module: "42" });
  });

  // ── ASR config regression ──
  // The config normalizer silently dropped config.asr because it was missing
  // from the whitelist + had no parsing code. This caused /dictation to 404
  // and the iOS app to crash.

  it("preserves asr config with sttEndpoint", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      asr: {
        sttEndpoint: "http://localhost:9847",
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.asr?.sttEndpoint).toBe("http://localhost:9847");
  });

  it("preserves asr.liveVoiceBackend grok-voice", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      asr: { sttEndpoint: "http://127.0.0.1:7936", liveVoiceBackend: "grok-voice" },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.asr?.liveVoiceBackend).toBe("grok-voice");
  });

  it("accepts asr.liveVoiceBackend openrouter with no STT endpoint", () => {
    // An OpenRouter-only server: Live Voice without local ASR or server dictation.
    const raw = { ...Storage.getDefaultConfig(dir), asr: { liveVoiceBackend: "openrouter" } };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.asr).toEqual({ liveVoiceBackend: "openrouter" });
  });

  it("accepts asr.liveVoiceBackend fish-realtime with a ws(s) endpoint only", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      asr: {
        liveVoiceBackend: "fish-realtime",
        fishRealtimeEndpoint: " ws://127.0.0.1:7939/v1/realtime ",
      },
    };
    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.asr).toEqual({
      liveVoiceBackend: "fish-realtime",
      fishRealtimeEndpoint: "ws://127.0.0.1:7939/v1/realtime",
    });

    const http = Storage.validateConfig(
      {
        ...raw,
        asr: { liveVoiceBackend: "fish-realtime", fishRealtimeEndpoint: "http://127.0.0.1:7939" },
      },
      dir,
      true,
    );
    expect(http.valid).toBe(false);
    expect(http.errors).toContain("config.asr.fishRealtimeEndpoint: expected ws(s) URL");
  });

  it("rejects an unknown asr.liveVoiceBackend in strict mode", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      asr: {
        sttEndpoint: "http://127.0.0.1:7936",
        liveVoiceBackend: "gpt-live",
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(false);
    expect(result.errors).toContain(
      "config.asr.liveVoiceBackend: expected yuwp, grok-voice, fish-realtime, or openrouter",
    );
  });

  it("rejects retired asr preserveAudio in strict mode", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      asr: {
        sttEndpoint: "http://localhost:9847",
        preserveAudio: false,
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(false);
    expect(result.errors).toContain("config.asr.preserveAudio: unknown key");
  });

  it("preserves asr.provider and asr.sttModel", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      asr: {
        provider: "http",
        sttModel: "yuwp-model",
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.asr).toEqual({
      provider: "http",
      sttModel: "yuwp-model",
    });
  });

  it.each(["openai-codex"])("rejects removed ASR provider %s", (provider) => {
    const result = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        asr: { provider },
      },
      dir,
      true,
    );
    expect(result.valid).toBe(false);
    expect(result.errors).toContain("config.asr.provider: expected http, openai, or xai");
  });

  it.each(["openai-codex"])(
    "does not turn removed %s into HTTP dictation on startup",
    (provider) => {
      writeFileSync(
        join(dir, "config.json"),
        JSON.stringify({
          ...Storage.getDefaultConfig(dir),
          asr: { provider, sttEndpoint: "https://api.openai.com", sttModel: "old-model" },
        }),
      );
      const storage = new Storage(dir);
      expect(storage.getConfig().asr).toBeUndefined();
      // Invalid operator config stays available for explicit correction.
      expect(JSON.parse(readFileSync(join(dir, "config.json"), "utf8")).asr.provider).toBe(
        provider,
      );
    },
  );

  it("rejects an invalid asr.provider", () => {
    const result = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        asr: { provider: "whisper" },
      },
      dir,
      true,
    );
    expect(result.valid).toBe(false);
    expect(result.errors).toContain("config.asr.provider: expected http, openai, or xai");
  });

  it("preserves an openai ASR provider with its model provider and language", () => {
    const result = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        asr: {
          provider: "openai",
          modelProvider: "openrouter",
          sttModel: "openai/whisper-large-v3-turbo",
          language: "en",
        },
      },
      dir,
      true,
    );
    expect(result.valid).toBe(true);
    expect(result.config?.asr).toEqual({
      provider: "openai",
      modelProvider: "openrouter",
      sttModel: "openai/whisper-large-v3-turbo",
      language: "en",
    });
  });

  it("keeps a valid read-aloud config and never enables one from invalid tts", () => {
    const validate = (tts: unknown) =>
      Storage.validateConfig({ ...Storage.getDefaultConfig(dir), tts }, dir, true);

    const valid = validate({ endpoint: " http://127.0.0.1:7938 ", voice: "elena" });
    expect(valid.valid).toBe(true);
    expect(valid.config?.tts).toEqual({ endpoint: "http://127.0.0.1:7938", voice: "elena" });

    const openai = validate({
      provider: "openai",
      modelProvider: "openrouter",
      model: "microsoft/mai-voice-2.1-flash",
      voice: "en-US-Harper:MAI-Voice-2.1-Flash",
      sampleRate: 24000,
      responseFormat: "wav",
    });
    expect(openai.valid).toBe(true);
    expect(openai.config?.tts).toEqual({
      provider: "openai",
      modelProvider: "openrouter",
      model: "microsoft/mai-voice-2.1-flash",
      voice: "en-US-Harper:MAI-Voice-2.1-Flash",
      sampleRate: 24000,
      responseFormat: "wav",
    });

    for (const [tts, error] of [
      [
        { provider: "http", endpoint: "http://127.0.0.1:7938" },
        "config.tts.provider: expected openai, yuwp, or xai",
      ],
      [{ endpoint: "127.0.0.1:7938" }, "config.tts.endpoint: expected http(s) URL"],
      [
        { provider: "openai" },
        "config.tts.endpoint: required for provider openai without modelProvider",
      ],
      [{ provider: "yuwp" }, "config.tts.endpoint: required for provider yuwp"],
      [{ provider: "xai", speed: 2 }, "config.tts.speed: unknown key"],
      [
        { provider: "openai", modelProvider: "openrouter", sampleRate: 7 },
        "config.tts.sampleRate: expected an integer from 8000 to 48000",
      ],
      [
        { provider: "openai", modelProvider: "openrouter", responseFormat: "mp3" },
        "config.tts.responseFormat: expected pcm or wav",
      ],
    ] as const) {
      const result = validate(tts);
      expect(result.valid, error).toBe(false);
      expect(result.errors).toContain(error);
    }
  });

  it("migrates tts http to openai with a /v1 base URL once", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      configVersion: 4,
      tts: { provider: "http", endpoint: "http://127.0.0.1:7938/", voice: "elena" },
    };
    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.configVersion).toBe(5);
    expect(result.config?.tts).toEqual({
      provider: "openai",
      endpoint: "http://127.0.0.1:7938/v1",
      voice: "elena",
      responseFormat: "wav",
    });

    const alreadyVersioned = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        configVersion: 4,
        tts: { provider: "http", endpoint: "https://openrouter.ai/api/v1" },
      },
      dir,
      true,
    );
    expect(alreadyVersioned.config?.tts?.endpoint).toBe("https://openrouter.ai/api/v1");
  });

  it("keeps an explicit pcm response format through the read-aloud migration", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      configVersion: 4,
      tts: { endpoint: "http://127.0.0.1:8880/v1", responseFormat: "pcm" },
    };
    const result = Storage.validateConfig(raw, dir, true);
    expect(result.config?.tts).toEqual({
      endpoint: "http://127.0.0.1:8880/v1",
      responseFormat: "pcm",
    });
    // The caller's object is input, not scratch space.
    expect(raw.tts).toEqual({ endpoint: "http://127.0.0.1:8880/v1", responseFormat: "pcm" });
  });

  it("rejects dictation that has no http(s) host to send audio to", () => {
    const validate = (asr: unknown) =>
      Storage.validateConfig({ ...Storage.getDefaultConfig(dir), asr }, dir, true);
    for (const [asr, error] of [
      [{ sttEndpoint: "127.0.0.1:7936" }, "config.asr.sttEndpoint: expected http(s) URL"],
      [
        { provider: "openai", sttEndpoint: "ftp://127.0.0.1:8000/v1" },
        "config.asr.sttEndpoint: expected http(s) URL",
      ],
      [
        { provider: "openai" },
        "config.asr.sttEndpoint: required for provider openai without modelProvider",
      ],
    ] as const) {
      const result = validate(asr);
      expect(result.valid, error).toBe(false);
      expect(result.errors).toContain(error);
    }
    expect(validate({ provider: "openai", sttEndpoint: "http://127.0.0.1:8000/v1" }).valid).toBe(
      true,
    );
  });

  it("never sends xAI dictation to another host than the endpoint it names", async () => {
    const asrFor = (sttEndpoint: string) =>
      Storage.validateConfig(
        { ...Storage.getDefaultConfig(dir), asr: { provider: "xai", sttEndpoint } },
        dir,
      ).config?.asr;
    for (const rejected of ["proxy.lan:8443", "ftp://proxy.lan/v1"]) {
      // Dropping only the endpoint would leave xai on its default, api.x.ai.
      expect(asrFor(rejected), rejected).toBeUndefined();
    }

    // xAI streams over a WebSocket, so a ws(s) proxy is a real endpoint for it.
    const asr = asrFor("wss://proxy.lan:8443");
    let opened: string | undefined;
    const stt = createSttProvider(asr!, {
      resolveApiKey: () => "key",
      fetchFn: () => Promise.reject(new TypeError("fetch failed")),
      createWebSocket: (url) => {
        opened = url;
        throw new Error("not connecting in a test");
      },
    });
    await expect(stt.start()).rejects.toThrow();
    expect(new URL(opened!).host).toBe("proxy.lan:8443");
  });

  it("migrates endpoint-only read aloud but leaves an api.x.ai endpoint as xai", () => {
    const migrated = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        configVersion: 4,
        tts: { endpoint: "http://127.0.0.1:7938" },
      },
      dir,
      true,
    );
    expect(migrated.config?.tts).toEqual({
      endpoint: "http://127.0.0.1:7938/v1",
      responseFormat: "wav",
    });

    const xai = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        configVersion: 4,
        tts: { endpoint: "https://api.x.ai" },
      },
      dir,
      true,
    );
    expect(xai.config?.tts).toEqual({ endpoint: "https://api.x.ai" });
  });

  it("omits asr when not present in config", () => {
    const raw = Storage.getDefaultConfig(dir);
    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.asr).toBeUndefined();
  });

  it("preserves Oppi docs prompt config", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      oppiDocsPrompt: {
        enabled: false,
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.oppiDocsPrompt?.enabled).toBe(false);
  });

  it("rejects invalid Oppi docs prompt config in strict mode", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      oppiDocsPrompt: {
        enabled: "nope",
        unknownField: true,
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(false);
    expect(result.errors).toContain("config.oppiDocsPrompt.enabled: expected boolean");
    expect(result.errors).toContain("config.oppiDocsPrompt.unknownField: unknown key");
  });

  it("preserves and validates the Oppi CLI prompt experiment", () => {
    const enabled = Storage.validateConfig(
      { ...Storage.getDefaultConfig(dir), oppiCliPrompt: { enabled: true } },
      dir,
      true,
    );
    expect(enabled.valid).toBe(true);
    expect(enabled.config?.oppiCliPrompt?.enabled).toBe(true);

    const invalid = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        oppiCliPrompt: { enabled: "yes", unknownField: true },
      },
      dir,
      true,
    );
    expect(invalid.valid).toBe(false);
    expect(invalid.errors).toContain("config.oppiCliPrompt.enabled: expected boolean");
    expect(invalid.errors).toContain("config.oppiCliPrompt.unknownField: unknown key");
  });

  it("keeps server metrics sampling opt-in: off without the key, on only when set", () => {
    const { serverMetrics: _omitted, ...withoutKey } = Storage.getDefaultConfig(dir);
    expect(Storage.validateConfig(withoutKey, dir, false).config?.serverMetrics?.enabled).toBe(
      false,
    );
    expect(
      Storage.validateConfig({ ...withoutKey, serverMetrics: { enabled: true } }, dir, true).config
        ?.serverMetrics?.enabled,
    ).toBe(true);
    const invalid = Storage.validateConfig(
      { ...withoutKey, serverMetrics: { enabled: "yes" } },
      dir,
      true,
    );
    expect(invalid.errors).toContain("config.serverMetrics.enabled: expected boolean");
    expect(invalid.config?.serverMetrics?.enabled).toBe(false);
  });

  it("defaults the OpenAI Codex plan quota opt-in off and validates it", () => {
    const defaults = Storage.validateConfig(Storage.getDefaultConfig(dir), dir, true);
    expect(defaults.valid).toBe(true);
    expect(defaults.config?.providerQuotas?.openaiUseCodexPlan).toBe(false);

    const enabled = Storage.validateConfig(
      { ...Storage.getDefaultConfig(dir), providerQuotas: { openaiUseCodexPlan: true } },
      dir,
      true,
    );
    expect(enabled.valid).toBe(true);
    expect(enabled.config?.providerQuotas?.openaiUseCodexPlan).toBe(true);

    const invalid = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        providerQuotas: { openaiUseCodexPlan: "yes", other: true },
      },
      dir,
      true,
    );
    expect(invalid.valid).toBe(false);
    expect(invalid.errors).toContain("config.providerQuotas.openaiUseCodexPlan: expected boolean");
    expect(invalid.errors).toContain("config.providerQuotas.other: unknown key");
  });

  it("rejects unknown transport configuration keys", () => {
    const result = Storage.validateConfig(
      { ...Storage.getDefaultConfig(dir), removedTransport: { enabled: true } },
      dir,
      true,
    );
    expect(result.valid).toBe(false);
    expect(result.errors).toContain("config.removedTransport: unknown key");
  });

  it("preserves image auto-resize config", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      images: {
        autoResize: true,
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.images?.autoResize).toBe(true);
  });

  it("rejects invalid image config in strict mode", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      images: {
        autoResize: "yes",
        unknownField: true,
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(false);
    expect(result.errors).toContain("config.images.autoResize: expected boolean");
    expect(result.errors).toContain("config.images.unknownField: unknown key");
  });

  it("keeps terminal.hostShell and rejects a non-boolean or unknown terminal key", () => {
    const configured = Storage.validateConfig(
      { ...Storage.getDefaultConfig(dir), terminal: { hostShell: false } },
      dir,
      true,
    );
    expect(configured.valid).toBe(true);
    expect(configured.config?.terminal).toEqual({ hostShell: false });

    const invalid = Storage.validateConfig(
      { ...Storage.getDefaultConfig(dir), terminal: { hostShell: "no", unknownField: true } },
      dir,
      true,
    );
    expect(invalid.valid).toBe(false);
    expect(invalid.errors).toContain("config.terminal.hostShell: expected boolean");
    expect(invalid.errors).toContain("config.terminal.unknownField: unknown key");
  });

  it("omits asr when sttEndpoint is empty", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      asr: { sttEndpoint: "  " },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    // Empty endpoint means no valid fields → asr omitted entirely
    expect(result.config?.asr).toBeUndefined();
  });

  it("rejects unknown asr config keys in strict mode", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      asr: {
        sttEndpoint: "http://localhost:9847",
        termSheetEnabled: true,
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(false);
    expect(result.errors).toContain("config.asr.termSheetEnabled: unknown key");
  });

  it("preserves asr backend http with sttEndpoint", () => {
    const raw = {
      ...Storage.getDefaultConfig(dir),
      asr: {
        backend: "http",
        sttEndpoint: "http://localhost:9847",
      },
    };

    const result = Storage.validateConfig(raw, dir, true);
    expect(result.valid).toBe(true);
    expect(result.config?.asr).toEqual({
      backend: "http",
      sttEndpoint: "http://localhost:9847",
    });
  });

  it("warns and drops asr backend pi-extension, keeping sttEndpoint", () => {
    const result = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        asr: {
          backend: "pi-extension",
          extension: "@earendil-works/pi-transcribe",
          sttEndpoint: "http://localhost:9847",
        },
      },
      dir,
      false,
    );
    expect(result.valid).toBe(true);
    expect(result.errors).toHaveLength(0);
    expect(result.warnings).toContain(
      "config.asr.backend: ignored pi-extension; server dictation is HTTP/Yuwp only",
    );
    expect(result.warnings).toContain(
      "config.asr.extension: ignored; Pi-extension STT is no longer supported",
    );
    expect(result.config?.asr).toEqual({
      sttEndpoint: "http://localhost:9847",
    });
  });

  it("omits asr when backend is pi-extension without sttEndpoint", () => {
    const npmSpec = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        asr: { backend: "pi-extension", extension: "npm:@earendil-works/pi-transcribe" },
      },
      dir,
      false,
    );
    expect(npmSpec.valid).toBe(true);
    expect(npmSpec.config?.asr).toBeUndefined();
    expect(npmSpec.warnings).toContain(
      "config.asr.backend: ignored pi-extension; server dictation is HTTP/Yuwp only",
    );
    expect(npmSpec.warnings).toContain(
      "config.asr.extension: ignored; Pi-extension STT is no longer supported",
    );

    const abs = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        asr: { backend: "pi-extension", extension: "/opt/pi-transcribe" },
      },
      dir,
      false,
    );
    expect(abs.valid).toBe(true);
    expect(abs.config?.asr).toBeUndefined();
  });

  it("rejects asr.backend pi-extension in strict updates", () => {
    const result = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        asr: {
          backend: "pi-extension",
          sttEndpoint: "http://localhost:9847",
        },
      },
      dir,
      true,
    );
    expect(result.valid).toBe(false);
    expect(result.errors).toContain("config.asr.backend: expected http");
  });

  it("rejects an invalid asr.backend", () => {
    const result = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        asr: { backend: "yuwp", sttEndpoint: "http://localhost:9847" },
      },
      dir,
      true,
    );
    expect(result.valid).toBe(false);
    expect(result.errors).toContain("config.asr.backend: expected http");
  });

  it("drops the retired 50/100 MiB upload caps on load and keeps an owner's own caps", () => {
    const write = (uploadStore: Record<string, unknown>): Storage => {
      writeFileSync(
        join(dir, "config.json"),
        JSON.stringify({
          ...Storage.getDefaultConfig(dir),
          uploadStore: { mode: "local", path: join(dir, "uploads"), ...uploadStore },
        }),
      );
      return new Storage(dir);
    };

    const retired = write({ maxFileBytes: 50 * 1024 * 1024, maxTurnBytes: 100 * 1024 * 1024 });
    expect(retired.getConfig().uploadStore).toEqual({
      mode: "local",
      path: join(dir, "uploads"),
      unusedTtlMs: 24 * 60 * 60 * 1000,
    });
    const onDisk = JSON.parse(readFileSync(join(dir, "config.json"), "utf8")) as {
      uploadStore: Record<string, unknown>;
    };
    expect(onDisk.uploadStore).not.toHaveProperty("maxFileBytes");
    expect(onDisk.uploadStore).not.toHaveProperty("maxTurnBytes");

    const owned = write({ maxFileBytes: 10 * 1024 ** 3, maxTurnBytes: 20 * 1024 ** 3 });
    expect(owned.getConfig().uploadStore).toMatchObject({
      maxFileBytes: 10 * 1024 ** 3,
      maxTurnBytes: 20 * 1024 ** 3,
    });
  });

  it("drops pi-extension asr on Storage load and keeps sttEndpoint", () => {
    const configPath = join(dir, "config.json");
    writeFileSync(
      configPath,
      JSON.stringify({
        ...Storage.getDefaultConfig(dir),
        asr: {
          backend: "pi-extension",
          extension: "@earendil-works/pi-transcribe",
          sttEndpoint: "http://localhost:9847",
        },
      }),
    );

    const storage = new Storage(dir);
    expect(storage.getConfig().asr).toEqual({
      sttEndpoint: "http://localhost:9847",
    });
  });

  it("loads a config with the retired extensions.voice key and drops it from disk", () => {
    const configPath = join(dir, "config.json");
    writeFileSync(
      configPath,
      JSON.stringify({
        ...Storage.getDefaultConfig(dir),
        port: 9123,
        extensions: { voice: { defaultVoiceId: "warm" } },
      }),
    );

    // `oppi config validate` is strict; an old file must still pass it.
    const strict = Storage.validateConfigFile(configPath, dir);
    expect(strict.valid).toBe(true);
    expect(strict.warnings).toContain("config.extensions: ignored; Oppi no longer reads it");

    const storage = new Storage(dir);
    expect(storage.getConfig().port).toBe(9123);
    expect(storage.getConfig()).not.toHaveProperty("extensions");
    const onDisk = JSON.parse(readFileSync(configPath, "utf-8")) as Record<string, unknown>;
    expect(onDisk).not.toHaveProperty("extensions");
    expect(onDisk.port).toBe(9123);
  });

  it("loads a config with the retired workspaceIdleTimeoutMs key and drops it from disk", () => {
    const configPath = join(dir, "config.json");
    writeFileSync(
      configPath,
      JSON.stringify({
        ...Storage.getDefaultConfig(dir),
        port: 9123,
        workspaceIdleTimeoutMs: 1_800_000,
      }),
    );

    // `oppi config validate` is strict; a file written by an older server must still pass it.
    const strict = Storage.validateConfigFile(configPath, dir);
    expect(strict.valid).toBe(true);
    expect(strict.warnings).toContain(
      "config.workspaceIdleTimeoutMs: ignored; Oppi no longer reads it",
    );

    const storage = new Storage(dir);
    expect(storage.getConfig().port).toBe(9123);
    expect(storage.getConfig()).not.toHaveProperty("workspaceIdleTimeoutMs");
    const onDisk = JSON.parse(readFileSync(configPath, "utf-8")) as Record<string, unknown>;
    expect(onDisk).not.toHaveProperty("workspaceIdleTimeoutMs");
    expect(onDisk.port).toBe(9123);
  });

  it("loads a config with retired feature switches and saves it without them, once", () => {
    const configPath = join(dir, "config.json");
    writeFileSync(
      configPath,
      JSON.stringify({
        ...Storage.getDefaultConfig(dir),
        features: { mcp: false, godotPane: true, browserPane: false, agents: true },
      }),
    );

    // `oppi config validate` is strict; a file written by an older server must still pass it.
    const strict = Storage.validateConfigFile(configPath, dir);
    expect(strict.valid).toBe(true);
    expect(strict.warnings).toContain(
      "config.features: retired switches ignored; Oppi no longer reads them",
    );

    const storage = new Storage(dir);
    expect(storage.getConfig().features).toEqual({ mcp: false });
    const rewritten = readFileSync(configPath, "utf-8");
    expect(JSON.parse(rewritten).features).toEqual({ mcp: false });

    // The next load finds nothing to migrate and leaves the file as it is.
    expect(new Storage(dir).getConfig().features).toEqual({ mcp: false });
    expect(readFileSync(configPath, "utf-8")).toBe(rewritten);
  });

  it("survives round-trip through Storage constructor with asr config", () => {
    const configPath = join(dir, "config.json");
    writeFileSync(
      configPath,
      JSON.stringify({
        ...Storage.getDefaultConfig(dir),
        asr: {
          sttEndpoint: "http://localhost:9847",
        },
      }),
    );

    const storage = new Storage(dir);
    const config = storage.getConfig();
    expect(config.asr).toEqual({ sttEndpoint: "http://localhost:9847" });
  });

  it("validateConfigFile reports parse errors with file path", () => {
    const configPath = join(dir, "bad-config.json");
    writeFileSync(configPath, "{ invalid json }");

    const result = Storage.validateConfigFile(configPath, dir, true);
    expect(result.valid).toBe(false);
    expect(result.errors.some((e) => e.startsWith(configPath))).toBe(true);
  });

  it("does not overwrite a truncated config.json and fails closed on load", () => {
    const configPath = join(dir, "config.json");
    const truncated = '{"port": 7749, "host": "0.0.0.0"';
    writeFileSync(configPath, truncated);

    expect(() => new Storage(dir)).toThrow(/invalid JSON|config\.json/i);
    expect(readFileSync(configPath, "utf8")).toBe(truncated);
  });

  it("normalizes publicUrl and accepts trusted proxy peers", () => {
    const result = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        publicUrl: "https://oppi.example.com/",
        proxy: { trustedPeers: ["127.0.0.1/32", "::1"] },
      },
      dir,
      true,
    );
    expect(result.valid).toBe(true);
    expect(result.config?.publicUrl).toBe("https://oppi.example.com");
    expect(result.config?.proxy?.trustedPeers).toEqual(["127.0.0.1", "::1"]);
  });

  it("rejects invalid publicUrl components", () => {
    for (const publicUrl of [
      "http://oppi.example.com",
      "https://user:pass@oppi.example.com",
      "https://oppi.example.com?x=1",
      "https://oppi.example.com#frag",
      "https://oppi.example.com/app",
    ]) {
      const result = Storage.validateConfig(
        { ...Storage.getDefaultConfig(dir), publicUrl },
        dir,
        true,
      );
      expect(result.valid).toBe(false);
      expect(result.errors.some((e) => e.startsWith("config.publicUrl:"))).toBe(true);
    }
  });

  it("rejects empty trustedPeers and proxy without publicUrl", () => {
    const emptyPeers = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        publicUrl: "https://oppi.example.com",
        proxy: { trustedPeers: [] },
      },
      dir,
      true,
    );
    expect(emptyPeers.valid).toBe(false);

    const noPublic = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        proxy: { trustedPeers: ["127.0.0.1/32"] },
      },
      dir,
      true,
    );
    expect(noPublic.valid).toBe(false);
    expect(noPublic.errors.some((e) => e.includes("requires publicUrl"))).toBe(true);
    expect(noPublic.config?.proxy).toBeUndefined();
  });

  it("clears an outstanding pairing token without issuing a replacement", () => {
    const storage = new Storage(dir);
    storage.ensurePaired();
    const token = storage.issuePairingToken();
    expect(storage.getConfig().pairingToken).toBe(token);
    storage.clearPairingToken();
    expect(storage.getConfig().pairingToken).toBeUndefined();
    expect(storage.getConfig().pairingTokenExpiresAt).toBeUndefined();
  });

  it("drops leftover proxy trust on load when publicUrl is empty", () => {
    const configPath = join(dir, "config.json");
    writeFileSync(
      configPath,
      JSON.stringify({
        ...Storage.getDefaultConfig(dir),
        publicUrl: "",
        proxy: { trustedPeers: ["127.0.0.1/32"] },
      }),
    );

    const storage = new Storage(dir);
    expect(storage.getConfig().publicUrl).toBeUndefined();
    expect(storage.getConfig().proxy).toBeUndefined();

    const persisted = JSON.parse(readFileSync(configPath, "utf8")) as {
      publicUrl?: string;
      proxy?: { trustedPeers?: string[] };
    };
    expect(persisted.publicUrl).toBe("");
    expect(persisted.proxy?.trustedPeers).toEqual(["127.0.0.1/32"]);
  });

  it("rejects tls.mode=cloudflare with the same unknown-mode error as any other mode", () => {
    const cloudflare = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        tls: { mode: "cloudflare" },
      },
      dir,
      true,
    );
    const unknown = Storage.validateConfig(
      {
        ...Storage.getDefaultConfig(dir),
        tls: { mode: "bogus" },
      },
      dir,
      true,
    );

    expect(cloudflare.valid).toBe(false);
    expect(cloudflare.errors).toEqual(unknown.errors);
    expect(cloudflare.errors).toEqual([
      "config.tls.mode: expected one of auto|tailscale|self-signed|manual|disabled",
    ]);
  });
});
