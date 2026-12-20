import * as c from "../ansi.js";
import { isHelpFlag, type ParsedCliArgs } from "./args.js";
import { PIN_HELP_TOPICS } from "./help-pin-topics.js";
import { PLUGIN_HELP_TOPICS } from "./help-plugin-topics.js";
import {
  captureHumanCliOutput,
  setCapturedCliExitCode,
  writeHumanLine,
  writeJsonEnvelope,
} from "./output.js";
import { THINKING_LEVELS } from "../thinking-levels.js";
import {
  VAULT_PACKAGE_TEAM_ID,
  vaultAdminCommand,
  vaultInstallCommand,
} from "../vault/admin-command.js";

/** The root-owned vault admin binary as the owner runs it. */
const VAULT_ADMIN = vaultAdminCommand([]);

export type CliHelpPath = readonly string[];

type HelpItem = {
  name: string;
  summary: string;
};

type HelpFlag = {
  /** The canonical long flag, `--name`. */
  name: string;
  /** Other spellings the command accepts for this flag: long aliases and parser shorts. */
  aliases?: string[];
  value?: string;
  summary: string;
  required?: boolean;
};

type HelpExample = {
  command: string;
  summary?: string;
};

export type HelpTopic = {
  path: string[];
  title: string;
  summary: string;
  usage?: string;
  description?: string[];
  commonFlows?: HelpExample[];
  subcommands?: HelpItem[];
  arguments?: HelpItem[];
  keys?: HelpItem[];
  flags?: HelpFlag[];
  notes?: string[];
  examples?: HelpExample[];
  /** The exit code for a command line this topic's command cannot use (a flag it lacks, a parse error); 1 when unset. */
  usageExitCode?: number;
};

type HelpJsonTopic = Omit<HelpTopic, "path"> & { path: string[] };

const HELP_TOPICS: HelpTopic[] = [
  {
    path: [],
    title: "Oppi CLI",
    summary: "Run and manage a local Oppi server.",
    commonFlows: [
      {
        command: "oppi init → oppi serve → oppi pair",
        summary: "first run, local server, iPhone pairing",
      },
      {
        command: "oppi server install → oppi server status",
        summary: "run the server in the background (launchd or systemd)",
      },
      {
        command: "oppi schedule help",
        summary: "schedule future or repeated agent work",
      },
      {
        command: "oppi session create --help",
        summary: "launch a session from scripts or automation",
      },
    ],
    subcommands: [
      { name: "init", summary: "write first-time config and owner credentials" },
      { name: "serve/start", summary: "start the local server in this terminal" },
      { name: "pair", summary: "show a signed pairing QR/link for the iOS app" },
      { name: "status", summary: "show server, network, and pairing status" },
      { name: "quota", summary: "show plan and remaining quota for configured model providers" },
      { name: "models", summary: "list enabled models grouped by provider, with quota" },
      {
        name: "vault",
        summary: "show, enable, disable, or approve routes for the credential vault",
      },
      { name: "doctor", summary: "run security and environment diagnostics" },
      { name: "server", summary: "install, restart, stop, or inspect the background service" },
      { name: "config", summary: "show, get, set, or validate server config" },
      { name: "workspace", summary: "list, inspect, create, update, and delete workspaces" },
      {
        name: "dictionary",
        summary: "edit server-owned dictation hints (also in Server Settings)",
      },
      { name: "worktree", summary: "list, create, open, and remove workspace worktrees" },
      {
        name: "session",
        summary: "list, launch, inspect, message, resume, fork, and stop sessions",
      },
      { name: "schedule", summary: "create and run scheduled agent work" },
      { name: "pin", summary: "list, add, rename, move, and remove the app's pins" },
      {
        name: "stream",
        summary: "add, list, and remove live streams the app can watch; show one under a tool call",
      },
      {
        name: "datasource",
        summary: "list the data sources charts and maps read: params, columns",
      },
      { name: "view", summary: "print a page of MCP Servers, Skills, Usage and the like as text" },
      {
        name: "render",
        summary: "check how the app draws a Markdown document's charts, tables, maps",
      },
      { name: "agent", summary: "create, inspect, update, archive, and launch saved Agents" },
      {
        name: "extensions",
        summary: "list, enable, disable, remove, restore, or reload extensions and plugins",
      },
      { name: "mcp", summary: "list MCP servers and change a server's settings" },
      { name: "wait", summary: "poll session state until a condition is true" },
      { name: "token", summary: "rotate the owner bearer token" },
      { name: "devices", summary: "list paired devices or revoke one" },
      { name: "update", summary: "check or update the npm-installed server and CLI" },
      { name: "uninstall", summary: "remove Oppi and everything it added to this computer" },
      { name: "version", summary: "print the installed package version" },
    ],
    notes: [
      "Default output is terminal-friendly for humans and agents; use '--json' for strict machine parsing.",
      "Help, version, init, serve, pair, status, doctor, config, server, update, uninstall, and render are available during setup; quota, models, workspace, worktree, session, Agent, schedule, pin, stream, datasource, view, devices, and wait commands require local owner credentials and a running server.",
      "Use '<noun> help' or '<command> --help' for flags and deeper examples.",
      "Use '--json' with help for an agent-readable description of the same topic.",
    ],
    examples: [
      { command: "oppi config set port 8080" },
      { command: "oppi config set asr.sttEndpoint http://127.0.0.1:7936" },
      { command: 'oppi config set tls \'{"mode":"self-signed"}\'' },
    ],
  },
  {
    path: ["init"],
    title: "Initialize Oppi",
    summary: "Write first-time config, generate owner credentials, and set TLS defaults.",
    usage: "oppi init [flags]",
    flags: [
      { name: "--data-dir", value: "<path>", summary: "config/data directory to initialize" },
      { name: "--port", value: "<number>", summary: "server port; defaults to 7749" },
      {
        name: "--max-sessions",
        value: "<count>",
        summary: "global concurrent session limit; defaults to 200",
      },
      { name: "--yes", summary: "non-interactive setup with defaults" },
      { name: "--force", summary: "continue when config already exists" },
    ],
    notes: [
      "Without --yes, init prompts when stdin is interactive.",
      "Init writes config.json, rotates the owner token, and generates identity keys.",
    ],
    examples: [{ command: "oppi init" }, { command: "oppi init --yes --data-dir ~/.config/oppi" }],
  },
  {
    path: ["serve"],
    title: "Serve",
    summary: "Start the Oppi server in the foreground.",
    usage: "oppi serve [--host <host>] [--data-dir <path>]",
    flags: [
      { name: "--host", value: "<host>", summary: "hostname/IP encoded in first-run pairing QR" },
      {
        name: "--data-dir",
        value: "<path>",
        summary: "data directory; wins over OPPI_DATA_DIR (default ~/.config/oppi)",
      },
    ],
    notes: [
      "On first run, serve creates owner credentials, enables TLS, and prints a pairing QR. It uses Tailscale TLS when the tailnet has HTTPS certificates and `tailscale cert` can issue one for this machine, otherwise self-signed TLS. Only a true first run (no owner token yet) chooses TLS: it keeps any tls.mode other than disabled, and keeps disabled when publicUrl + proxy.trustedPeers configure a trusted HTTP reverse proxy. A later start switches a self-signed mode the first run chose for itself to Tailscale TLS once certificates are on, but only on the default bind (no `host`), with no device paired and no pairing invite pending; a mode you set, including disabled, and a `host` you set, stays.",
      "On a default bind (no `host`), only loopback and Tailscale addresses are served. Phones pair over Tailscale with HTTPS certificates, or over the local network after 'oppi config set host 0.0.0.0 && oppi server restart'.",
      "Until a device has enrolled, a start in a terminal prints a fresh pairing QR unless an invite is still pending. When no invite can be minted, it prints the exact steps instead. Without a terminal (a background service, a log) it prints none. Run 'oppi pair' for a new code; it replaces any pending invite.",
      "Ctrl+C stops the foreground server and disconnects every paired device. 'oppi server install' keeps it running in the background.",
      "With OPPI_STATE_STORE_URL set (and OPPI_STATE_STORE_TOKEN, its bearer token), serve keeps durable chats in that state store and copies the rest of the server's state there, restoring it before it starts on a new disk.",
    ],
    examples: [{ command: "oppi serve" }, { command: "oppi serve --host mac-studio.local" }],
  },
  {
    path: ["start"],
    title: "Start",
    summary: "Alias for 'oppi serve'.",
    usage: "oppi start [--host <host>] [--data-dir <path>]",
    flags: [
      { name: "--host", value: "<host>", summary: "hostname/IP encoded in first-run pairing QR" },
      {
        name: "--data-dir",
        value: "<path>",
        summary: "data directory; wins over OPPI_DATA_DIR (default ~/.config/oppi)",
      },
    ],
    examples: [{ command: "oppi start" }],
  },
  {
    path: ["pair"],
    title: "Pair",
    summary: "Generate a signed pairing QR/link, or a pairing code, for the Oppi iOS app.",
    usage: "oppi pair [name] [flags]",
    arguments: [{ name: "name", summary: "optional display name for the pairing invite" }],
    flags: [
      { name: "--host", value: "<host>", summary: "hostname/IP encoded in the invite" },
      { name: "--json", summary: "write the invite (or code) payload as JSON" },
      { name: "--ttl", value: "<duration>", summary: "1s to 30d; default 90s (10m with --code)" },
      { name: "--code", summary: "mint a code to type with the server address" },
      { name: "--preapproved", summary: "with --code: no approval on other devices" },
      { name: "--name", value: "<label>", summary: "with --code: the device's listed name" },
      {
        name: "--max-uses",
        value: "<n>",
        summary: "with --code: devices the code pairs, 1 to 10; default 1",
      },
      { name: "--revoke", summary: "with --code: clear the pairing code" },
      {
        name: "--check",
        summary:
          "exit 0 when an invite could be minted, without issuing one (the installer uses it)",
      },
    ],
    notes: [
      "The QR and link carry the same signed invite.",
      "A default bind has only loopback and Tailscale addresses. Without tls.mode=tailscale (or an explicit --host or publicUrl) `oppi pair` refuses and names the exact steps: Tailscale HTTPS certificates first, same Wi-Fi second. The app reaches a Tailscale name through its in-app connection and never an IP, so an automatic 100.x invite would not pair.",
      "Invites are single-use. Issuing a new invite replaces any outstanding one.",
      "Use a long --ttl only for asynchronous hand-offs such as App Review notes.",
      "When another device is already paired, an invite with a --ttl over 90s needs approval on that device within 2 minutes of being used; every new device also alerts the paired devices.",
      "When publicUrl is set, the invite advertises that HTTPS origin and omits the origin TLS leaf pin.",
      "--host must not conflict with publicUrl.",
      "A pairing code needs a CA-trusted HTTPS origin (publicUrl, tls.mode=tailscale, or manual). Each time /pair accepts it or queues it for approval it spends one use; after --max-uses (default 1) it is gone, and its expiry still applies. Each device gets its own identity and pairs once per key. --revoke, expiry, or revoking a device it paired stops further uses but keeps the devices it paired; `oppi status` shows the uses left. It has its own slot: a new code replaces the old code but not an outstanding invite link, and the reverse; `oppi token rotate` clears both. Without --preapproved, a single-use code follows the invite approval rule, and a code for several devices needs approval for each one once a device is paired. It prints only on a terminal or with --json.",
    ],
    examples: [
      { command: 'oppi pair "Alex"' },
      { command: 'oppi pair --code --ttl 14d --preapproved --name "App Review" --json' },
      { command: "oppi pair --code --ttl 7d --preapproved --max-uses 3" },
      { command: "oppi pair --host mac-studio.local" },
      { command: "oppi pair --json" },
      { command: 'oppi pair "App Review" --ttl 14d --json' },
    ],
  },
  {
    path: ["status"],
    title: "Status",
    summary: "Show server config, Local Network addresses, Tailscale status, and pairing state.",
    usage: "oppi status [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: ["This reads local config and host network state; it does not contact the server API."],
    examples: [{ command: "oppi status" }],
  },
  {
    path: ["quota"],
    title: "Provider quotas",
    summary: "Show plan, usage windows, reset times, and balances for model providers.",
    usage: "oppi quota [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "Quota data comes from the running server's normalized provider-quota adapters.",
      "Providers without credentials or usage windows remain visible so missing configuration is explicit.",
    ],
    examples: [{ command: "oppi quota" }, { command: "oppi quota --json" }],
  },
  {
    path: ["models"],
    title: "Models",
    summary: "List enabled models grouped by provider, with quota and context window.",
    usage: "oppi models [query] [--json]",
    arguments: [{ name: "[query]", summary: "optional fuzzy filter on provider, name, or id" }],
    flags: [
      { name: "--query", value: "<text>", summary: "same as the positional query" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Groups match the in-app model picker: provider sections, then name, canonical id, and context window.",
      "Provider quota uses the same green / yellow / red remaining-percent colors as 'oppi quota'.",
      "Providers whose models are all authKind=local are labeled Local and carry local=true in JSON. Missing quota on a cloud provider is still 'No quota reported'.",
      "The catalog is GET /models, filtered by Pi enabledModels. Quota comes from /server/provider-quotas.",
    ],
    examples: [
      { command: "oppi models" },
      { command: "oppi models sol" },
      { command: "oppi models --json" },
    ],
  },
  {
    path: ["doctor"],
    title: "Doctor",
    summary:
      "Run security, TLS, background service, runtime, model provider, and environment diagnostics.",
    usage: "oppi doctor",
    notes: [
      "Doctor exits non-zero for critical failures.",
      "It fails when no address a phone can use exists (no host, no publicUrl, and no Tailscale HTTPS name) and names the exact steps, the same ones `oppi pair` gives.",
      "It inspects TLS files but does not generate missing certificate material.",
      "It warns when no built-in model provider has credentials. Connect one in the app's Providers screen. A foreground 'oppi serve' also reads provider API key environment variables; an installed background service does not, so doctor counts only what the service can see.",
    ],
    examples: [{ command: "oppi doctor" }],
  },
  {
    path: ["update"],
    title: "Update",
    summary: "Check or update the npm-installed Oppi server and CLI.",
    usage: "oppi update [flags]",
    flags: [
      { name: "--check", summary: "check update status without installing" },
      { name: "--dry", summary: "show the npm update command without installing" },
    ],
    notes: [
      "Oppi server and CLI versions are installed together as the oppi-server npm package.",
      "Only a global npm install can be updated this way. The iPhone Server screen uses the same check.",
      "Restart the running server after a CLI update. An in-app update restarts the process itself.",
    ],
    examples: [{ command: "oppi update --check" }, { command: "oppi update" }],
  },
  {
    path: ["uninstall"],
    title: "Uninstall",
    summary: "Remove Oppi and everything it added to this computer.",
    usage: "oppi uninstall [--delete-data | --keep-data]",
    flags: [
      { name: "--delete-data", summary: "also delete the data folder without asking" },
      { name: "--keep-data", summary: "keep the data folder without asking" },
    ],
    notes: [
      "Removes the background service, a server install.sh started without one, Linux lingering if Oppi turned it on, Oppi's Auto-Name entry in Pi's settings.json, the PATH line install.sh added to your shell profile, the ~/.local/bin/oppi link, and ~/.oppi.",
      "Then asks whether to delete the data folder (~/.config/oppi, or OPPI_DATA_DIR): your chats, settings, and paired devices. Without a terminal and without a flag, it keeps the folder.",
      "An npm global install stays; the command prints how to remove it. 'oppi server uninstall' removes only the service.",
    ],
    examples: [{ command: "oppi uninstall" }, { command: "oppi uninstall --delete-data" }],
  },
  {
    path: ["token"],
    title: "Token",
    summary: "Rotate the owner bearer token.",
    usage: "oppi token rotate",
    subcommands: [{ name: "rotate", summary: "generate a new owner token" }],
    notes: [
      "Existing clients become unauthorized after rotation and must be paired again.",
      "The server must already be paired before token rotation can run.",
    ],
    examples: [{ command: "oppi token rotate" }],
  },
  {
    path: ["token", "rotate"],
    title: "Rotate owner token",
    summary: "Generate a new owner bearer token and invalidate existing clients.",
    usage: "oppi token rotate",
    notes: ["Existing clients must be re-paired with 'oppi pair' after rotation."],
    examples: [{ command: "oppi token rotate" }],
  },
  {
    path: ["devices"],
    title: "Devices",
    summary: "List the devices paired with this server, or revoke one.",
    usage: "oppi devices <subcommand>",
    subcommands: [
      { name: "list", summary: "list paired devices with state and last use (default)" },
      { name: "revoke <id>", summary: "revoke one device and invalidate its access tokens" },
    ],
    notes: ["Devices commands need local owner credentials and a running server."],
    examples: [{ command: "oppi devices list" }, { command: "oppi devices revoke <id>" }],
  },
  {
    path: ["devices", "list"],
    title: "List devices",
    summary: "List paired devices with their id, name, state, and last use.",
    usage: "oppi devices list",
    examples: [{ command: "oppi devices list" }],
  },
  {
    path: ["devices", "revoke"],
    title: "Revoke device",
    summary: "Revoke one paired device; its access tokens are invalidated immediately.",
    usage: "oppi devices revoke <id>",
    arguments: [{ name: "<id>", summary: "device id from 'oppi devices list'" }],
    examples: [{ command: "oppi devices revoke <id>" }],
  },
  {
    path: ["config"],
    title: "Config",
    summary: "Show, read, update, or validate local Oppi server config.",
    usage: "oppi config <subcommand> [args] [flags]",
    subcommands: [
      { name: "show", summary: "print current config as formatted JSON" },
      { name: "get <key>", summary: "print one config value" },
      { name: "set <key> <value>", summary: "update one supported config value" },
      { name: "validate", summary: "validate a config file" },
    ],
    notes: [
      "Config paths use dot notation, for example tls.mode or runtimeEnv.TTS_BASE_URL.",
      "Run 'oppi config set --help' for common keys and value formats.",
    ],
    examples: [
      { command: "oppi config show" },
      { command: "oppi config get port" },
      { command: "oppi config set asr.sttEndpoint http://127.0.0.1:7936" },
    ],
  },
  {
    path: ["config", "show"],
    title: "Show config",
    summary: "Print current or default config as formatted JSON.",
    usage: "oppi config show [--default] [--json]",
    flags: [
      { name: "--default", summary: "show built-in defaults instead of current config" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [{ command: "oppi config show" }, { command: "oppi config show --default" }],
  },
  {
    path: ["config", "get"],
    title: "Get config",
    summary: "Print one config value.",
    usage: "oppi config get <key> [--json]",
    arguments: [
      { name: "<key>", summary: "config path such as port, tls.mode, or runtimeEnv.NAME" },
    ],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: ["The output is intentionally plain so scripts can read it."],
    examples: [{ command: "oppi config get port" }, { command: "oppi config get tls.mode" }],
  },
  {
    path: ["config", "set"],
    title: "Set config",
    summary: "Update one supported config value.",
    usage: "oppi config set <key> <value> [--json]",
    arguments: [
      { name: "<key>", summary: "supported config key or runtimeEnv.<NAME>" },
      { name: "<value>", summary: "string, number, boolean, or JSON depending on the key" },
    ],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    keys: [
      { name: "port", summary: "number; server port" },
      { name: "host", summary: "string; bind address" },
      { name: "maxSessionsGlobal", summary: "number; global concurrent session limit" },
      { name: "runtimePathEntries", summary: "JSON array; runtime PATH entries" },
      { name: "runtimeEnv.<NAME>", summary: "string; one runtime environment variable" },
      {
        name: "profile",
        summary:
          "string; durable-only runs only durable sessions: no classic, Incognito, Pi session import, or Mirror (restart)",
      },
      { name: "tls.mode", summary: "string; disabled, self-signed, tailscale, or manual" },
      { name: "tls.certPath", summary: "string; manual TLS certificate path" },
      {
        name: "publicUrl",
        summary: "string; phone-facing https origin, e.g. https://oppi.example.com",
      },
      {
        name: "proxy.trustedPeers",
        summary: "JSON array; immediate proxy peer CIDRs as Oppi sees them",
      },
      {
        name: "providerQuotas.openaiUseCodexPlan",
        summary:
          "boolean; show legacy Codex plan-wide usage on the OpenAI row (same account; restart)",
      },
      {
        name: "auth.tailscalePairing",
        summary: "boolean; allow same-user Tailscale pairing (default true; restart)",
      },
      {
        name: "auth.module",
        summary: "string; absolute path to an owner auth module (restart; fails closed)",
      },
      { name: "asr.backend", summary: "string; http" },
      { name: "asr.provider", summary: "string; http, openai, or xai" },
      { name: "asr.modelProvider", summary: "string; Pi model provider for an openai STT backend" },
      {
        name: "asr.sttEndpoint",
        summary: "string; STT backend base URL (OpenAI-style URLs include /v1)",
      },
      { name: "asr.sttModel", summary: "string; STT model id" },
      { name: "asr.language", summary: "string; BCP-47 language for openai transcription" },
      { name: "tts.provider", summary: "string; read-aloud provider: openai, yuwp, or xai" },
      { name: "tts.modelProvider", summary: "string; Pi model provider for an openai TTS backend" },
      {
        name: "tts.endpoint",
        summary: "string; read-aloud base URL (openai: includes /v1; yuwp: Yuwp TTS)",
      },
      { name: "tts.model", summary: "string; read-aloud model id (openai, yuwp)" },
      { name: "tts.voice", summary: "string; read-aloud voice id" },
      { name: "tts.language", summary: "string; xai language (BCP-47 or auto)" },
      { name: "tts.sampleRate", summary: "number; openai PCM rate in Hz (default 24000, mono)" },
      {
        name: "tts.responseFormat",
        summary: "string; openai audio: pcm (default, streamed) or wav (decoded with its rate)",
      },
      {
        name: "asr.liveVoiceBackend",
        summary: "string; Live Voice media: yuwp, grok-voice, fish-realtime, or openrouter",
      },
      {
        name: "asr.fishRealtimeEndpoint",
        summary: "string; Fish Realtime ws(s) socket (default ws://127.0.0.1:7939/v1/realtime)",
      },
      { name: "images.autoResize", summary: "boolean; resize large image uploads" },
      {
        name: "fileEditing.hostFiles",
        summary: "boolean; edit home files outside workspaces (default true; restart)",
      },
      {
        name: "terminal.hostShell",
        summary:
          "boolean; whether this host has a shell devices can reach (default true; hides folder terminals, not access; restart)",
      },
    ],
    notes: [
      'JSON-valued keys must receive valid JSON, for example \'{"mode":"self-signed"}\'.',
      "Run 'oppi config set' without enough arguments to print the complete supported-key list with current values.",
    ],
    examples: [
      { command: "oppi config set port 8080" },
      { command: "oppi config set runtimeEnv.TTS_BASE_URL http://127.0.0.1:7937" },
      { command: "oppi config set tls.mode self-signed" },
    ],
  },
  {
    path: ["config", "validate"],
    title: "Validate config",
    summary: "Validate a config file and report errors or warnings.",
    usage: "oppi config validate [--config-file <path>] [--json]",
    flags: [
      {
        name: "--config-file",
        value: "<path>",
        summary: "config file to validate; defaults to current config",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "JSON data: path, valid, errors, warnings. An invalid config is still an ok envelope with valid: false and code: config_invalid; check valid or code, not ok.",
    ],
    examples: [
      { command: "oppi config validate" },
      { command: "oppi config validate --config-file /tmp/config.json" },
    ],
  },
  {
    path: ["server"],
    title: "Background server",
    summary:
      "Manage the background server: a LaunchAgent on macOS, a systemd user service on Linux.",
    usage: "oppi server <subcommand> [flags]",
    subcommands: [
      { name: "install", summary: "install and start the background service" },
      { name: "uninstall", summary: "stop and remove the background service" },
      { name: "status", summary: "show background service status" },
      { name: "restart", summary: "restart the background server" },
      { name: "stop", summary: "stop the background server" },
    ],
    notes: [
      "The service starts Oppi automatically (macOS: at login; Linux: at boot with lingering, else at login) and restarts it after crashes.",
      "Linux uses ~/.config/systemd/user/oppi.service; logs: journalctl --user -u oppi.",
    ],
    examples: [
      { command: "oppi server install" },
      { command: "oppi server status" },
      { command: "oppi server restart" },
    ],
  },
  {
    path: ["server", "install"],
    title: "Install background server",
    summary:
      "Install the LaunchAgent (macOS) or systemd user service (Linux) that keeps Oppi running.",
    usage: "oppi server install [--data-dir <path>]",
    flags: [
      { name: "--data-dir", value: "<path>", summary: "data directory for the installed service" },
    ],
    notes: [
      "The service runs Node by absolute path: OPPI_NODE when set (the install.sh launcher sets it), else Homebrew or system Node, else the Node running this command.",
      "Linux: also tries loginctl enable-linger so Oppi keeps running after logout, and reports when that needs an admin.",
    ],
    examples: [
      { command: "oppi server install" },
      { command: "oppi server install --data-dir ~/.config/oppi" },
    ],
  },
  {
    path: ["server", "uninstall"],
    title: "Uninstall background server",
    summary: "Stop and remove the Oppi background service.",
    usage: "oppi server uninstall",
    notes: ["To remove Oppi and everything it added, run 'oppi uninstall'."],
    examples: [{ command: "oppi server uninstall" }],
  },
  {
    path: ["server", "status"],
    title: "Background server status",
    summary: "Show service installation, PID, runtime path, CLI path, and data dir.",
    usage: "oppi server status [--json]",
    flags: [
      {
        name: "--json",
        summary:
          "write the standard JSON envelope: data.service (manager, installed, running, pid) and data.server (pid, version, port, listening of the server on this data directory, or null)",
      },
    ],
    examples: [{ command: "oppi server status" }, { command: "oppi server status --json" }],
  },
  {
    path: ["server", "restart"],
    title: "Restart background server",
    summary:
      "Restart the background server through launchd or systemd, or once running turns finish with --drain.",
    usage:
      "oppi server restart [--drain [--max-wait <duration>] [--wait] | --status | --cancel] [--json]",
    flags: [
      {
        name: "--drain",
        summary:
          "restart once busy sessions finish their current turn; new prompts and follow-ups are held and run after the restart",
      },
      {
        name: "--max-wait",
        summary:
          "with --drain: longest wait before restarting anyway (default 10m; 30s, 15m, 1h; bare numbers are seconds)",
      },
      {
        name: "--wait",
        summary:
          "with --drain: return once the restarted server answers (exit 1 if cancelled or it does not come back)",
      },
      { name: "--status", summary: "show the pending --drain restart, if any" },
      { name: "--cancel", summary: "cancel a pending --drain restart and send what it held" },
      {
        name: "--json",
        summary: "with --drain, --status, or --cancel: write the standard JSON envelope",
      },
    ],
    notes: [
      "Use this after config or runtime changes when Oppi runs as a background service.",
      "Without --drain the restart is immediate: busy sessions are interrupted and resume afterward.",
      "--drain asks the server that owns this data directory (OPPI_DATA_DIR) to re-exec itself, so it also works for a foreground or Mac app server. A steer into a running turn, and messages a running session sends to its children, still go through. A session waiting on your answer does not hold the restart. At the --max-wait deadline the server restarts anyway: durable sessions continue their run, classic sessions are interrupted and continued. Exit code 4 means the running server predates --drain.",
    ],
    examples: [
      { command: "oppi server restart" },
      { command: "oppi server restart --drain" },
      { command: "oppi server restart --drain --max-wait 30m" },
      { command: "oppi server restart --status" },
      { command: "oppi server restart --cancel" },
    ],
  },
  {
    path: ["server", "stop"],
    title: "Stop background server",
    summary: "Stop the background server through launchd or systemd.",
    usage: "oppi server stop",
    examples: [{ command: "oppi server stop" }],
  },
  {
    path: ["version"],
    title: "Version",
    summary: "Print the installed oppi-server package version.",
    usage: "oppi version [--json]",
    flags: [
      { name: "--json", summary: "write the standard JSON envelope: data.name, data.version" },
    ],
    notes: ["Aliases: oppi --version, oppi -v."],
    examples: [{ command: "oppi version" }, { command: "oppi version --json" }],
  },
  {
    path: ["dictionary"],
    title: "Dictation dictionary",
    summary:
      "Edit the same server-owned dictation lists as iPhone Server Settings, by hand or from a session.",
    usage:
      "oppi dictionary list|add|remove|forget [--workspace ID] [--phrase TEXT | --phrases @- | --file PATH] [--json]",
    flags: [
      {
        name: "--workspace",
        value: "<id>",
        summary: "stable workspace id for This Workspace; omit for All Workspaces",
      },
      { name: "--phrase", value: "<text>", summary: "literal phrase for one-shot add or remove" },
      {
        name: "--phrases",
        value: "@-",
        summary: "add JSON array of strings or newline-separated phrases from stdin",
      },
      { name: "--file", value: "<path>", summary: "add phrases from a file in either format" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [
      { command: "oppi dictionary add --phrase 'Alex Ifone'" },
      { command: "printf 'Yuwp\\nAlex Ifone\\n' | oppi dictionary add --phrases @-" },
      { command: "oppi dictionary list --workspace <id> --json" },
      { command: "oppi dictionary forget --workspace <id>" },
    ],
    notes: [
      "These short jargon phrases are hints, not replacements or guaranteed corrections. Humans and sessions share the same lists via CLI/HTTP or iPhone Server Settings. At most 100 saved phrases per scope, 256 UTF-8 bytes per phrase; take limits also include 8192 total UTF-8 bytes. Add reports skipped duplicates, phrase-bytes, and cap overflows.",
      "Server dictation requires a separate default-off iPhone opt-in to send selected phrases to the paired server and its configured ASR provider.",
    ],
  },
  ...PIN_HELP_TOPICS,
  {
    path: ["stream"],
    title: "Live streams",
    summary:
      "Define live streams: a local program publishes RTMP to the server on 127.0.0.1, and paired devices watch it in the app.",
    usage:
      "oppi stream add <name> | list | read <name> | pause <name> | resume <name> | remove <name> | show <name> | hide <name> [--json]",
    subcommands: [
      { name: "add <name>", summary: "define a stream; prints its push URL and producer commands" },
      {
        name: "list",
        summary:
          "list streams, their state (live, not live, paused), devices watching, local readers, who added each and started its publish, push URLs, and the listener",
      },
      {
        name: "read <name>",
        summary:
          "write the stream as FLV to stdout, from its last keyframe; waits for a publish and exits 0 when it ends",
      },
      {
        name: "watch <name>",
        summary:
          'print the stream\'s watchers (devices watching plus local readers) as JSON lines, {"name","watchers"}: now, then at each change',
      },
      {
        name: "pause <name>",
        summary:
          "stop a stream: its publisher drops and its key is refused until you resume it, across restarts",
      },
      { name: "resume <name>", summary: "take publishes to a paused stream again" },
      {
        name: "remove <name>",
        summary: "remove a stream; its viewers end and its publisher drops",
      },
      {
        name: "show <name>",
        summary:
          "from a tool call (bash, code mode): show the stream live under that call's row in the app until the call ends",
      },
      { name: "hide <name>", summary: "take the stream off the calling session's tool rows" },
    ],
    flags: [
      { name: "--json", summary: "write the standard JSON envelope" },
      {
        name: "--session <id>",
        summary: "show or hide: the durable session, instead of the calling one",
      },
      { name: "--label <text>", summary: "show: what the live view calls the stream" },
    ],
    notes: [
      "Needs the Live Streams switch (off by default): Server Settings, or 'oppi config set features.liveStreams true'. The RTMP listener binds 127.0.0.1 only, on liveStreams.rtmpPort (default 1935), while the switch is on and a stream exists.",
      "A name is 1–32 lowercase letters, digits and hyphens. The push URL's key only publishes; it never goes to a device and grants no viewing.",
      "Paired devices can stop and resume a stream too (Stop Stream in the app's viewer), never add or remove one or see its key. A paused stream's producer is refused with NetStream.Publish.Denied each time it tries.",
      "H.264, or HEVC over Enhanced RTMP; audio is dropped. Keep one keyframe a second and no B-frames. Through ffmpeg, encode with x264 '-tune zerolatency': its VideoToolbox encoders hold 5 to 12 frames even with '-realtime 1'.",
      "Open a stream in the app with oppi://stream/<name>; show it in Markdown with ![label](stream:<name>).",
      "add and show run from a session's tool call make the stream, or its publish, that session's (OPPI_CALLER_SESSION_ID): the app shows who started each live stream, and a session's start alerts devices with push on, once per session and stream.",
      "watch is for a producer that stops work while nobody watches: it pushes each change, so there is nothing to poll. It stays open through pauses, publishes and the stream's removal (0), and exits 1 when the server stops or the connection drops, so the producer can go back to running. An RTMP publisher that sends nothing for 30 s is dropped: stop the publish at 0 and publish again at the next watcher, which then gets a keyframe at once.",
      "read is for programs on this Mac, agents included: pipe it to ffmpeg to record or take a frame. It ends at the publish's end or a change of resolution or codec, and exits 1 when the stream is removed, Live Streams goes off, or the server stops. A reader that falls behind skips to the next keyframe. It takes no --json.",
    ],
    examples: [
      { command: "oppi stream add sim" },
      {
        command:
          "idb video-stream --udid <udid> --format mjpeg --fps 30 | ffmpeg -fflags nobuffer -flags low_delay -probesize 32 -analyzeduration 0 -use_wallclock_as_timestamps 1 -f mjpeg -i - -fps_mode passthrough -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -f flv '<push URL>'",
      },
      {
        command:
          "ffmpeg -re -f lavfi -i testsrc2=size=1280x720:rate=30 -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -f flv '<push URL>'",
      },
      { command: "oppi stream list --json" },
      {
        command:
          "oppi stream read sim | ffmpeg -f flv -i - -c copy -movflags +frag_keyframe+empty_moov sim.mp4",
      },
      { command: "oppi stream pause sim" },
      { command: "oppi stream resume sim" },
      { command: "oppi stream remove sim" },
      { command: "oppi stream show sim --label Simulator" },
    ],
  },
  ...PLUGIN_HELP_TOPICS,
  {
    path: ["workspace"],
    title: "Workspaces",
    summary:
      "List, inspect, create, update, and delete configured Oppi workspaces through the local API.",
    usage: "oppi workspace <subcommand> [flags]",
    subcommands: [
      { name: "list", summary: "list configured workspaces" },
      { name: "get <workspace>", summary: "show one workspace by id or unique name" },
      { name: "create", summary: "create a workspace from flags and an optional JSON definition" },
      { name: "update <workspace>", summary: "update a workspace from flags or JSON" },
      { name: "delete <workspace>", summary: "delete a workspace from the server catalog" },
    ],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [
      { command: "oppi workspace list" },
      { command: "oppi workspace create --name Oppi --host-mount ~/workspace/oppi --json" },
      { command: "oppi workspace get oppi --json" },
    ],
  },
  {
    path: ["workspace", "list"],
    title: "List workspaces",
    summary: "List configured workspaces.",
    usage: "oppi workspace list [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi workspace list" }, { command: "oppi workspace list --json" }],
  },
  {
    path: ["workspace", "get"],
    title: "Get workspace",
    summary: "Show one workspace by workspace id or unique name.",
    usage: "oppi workspace get <workspace> [--json]",
    arguments: [{ name: "<workspace>", summary: "workspace id or unique name" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [
      { command: "oppi workspace get ws_123" },
      { command: "oppi workspace get oppi --json" },
    ],
  },
  {
    path: ["workspace", "create"],
    title: "Create workspace",
    summary:
      "Create a workspace from --name, optional field flags, and an optional JSON definition file.",
    usage:
      "oppi workspace create --name <name> [--host-mount <path>] [--definition <file>] [--json]",
    flags: [
      { name: "--name", value: "<name>", summary: "workspace display name", required: true },
      {
        name: "--host-mount",
        value: "<path>",
        summary: "host directory mounted as the workspace root; omit to let Oppi create one",
      },
      { name: "--description", value: "<text>", summary: "workspace description" },
      { name: "--icon", value: "<text>", summary: "SF Symbol name or emoji" },
      {
        name: "--icon-image",
        value: "<file>",
        summary: "PNG or WebP file on this host (at most 1 MiB); not with --icon",
      },
      { name: "--system-prompt", value: "<text>", summary: "workspace system prompt text" },
      { name: "--runtime", value: "<host|sandbox>", summary: "workspace runtime mode" },
      { name: "--definition", value: "<file>", summary: "JSON CreateWorkspaceRequest fields" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [
      { command: "oppi workspace create --name Oppi --host-mount ~/workspace/oppi --json" },
    ],
  },
  {
    path: ["workspace", "update"],
    title: "Update workspace",
    summary: "Update a workspace by id or unique name from field flags or a JSON definition file.",
    usage: "oppi workspace update <workspace> [--name <name>] [--definition <file>] [--json]",
    arguments: [{ name: "<workspace>", summary: "workspace id or unique name" }],
    flags: [
      { name: "--name", value: "<name>", summary: "workspace display name" },
      {
        name: "--host-mount",
        value: "<path>",
        summary: "host directory mounted as the workspace root",
      },
      { name: "--description", value: "<text>", summary: "workspace description" },
      { name: "--icon", value: "<text>", summary: "SF Symbol name or emoji" },
      {
        name: "--icon-image",
        value: "<file>",
        summary: "PNG or WebP file on this host (at most 1 MiB); not with --icon",
      },
      { name: "--system-prompt", value: "<text>", summary: "workspace system prompt text" },
      { name: "--runtime", value: "<host|sandbox>", summary: "workspace runtime mode" },
      { name: "--definition", value: "<file>", summary: "JSON UpdateWorkspaceRequest fields" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [{ command: "oppi workspace update ws_123 --runtime sandbox --json" }],
  },
  {
    path: ["workspace", "delete"],
    title: "Delete workspace",
    summary: "Delete a workspace from the server catalog.",
    usage: "oppi workspace delete <workspace> [--json]",
    arguments: [{ name: "<workspace>", summary: "workspace id or unique name" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi workspace delete ws_123 --json" }],
  },
  {
    path: ["worktree"],
    title: "Worktrees",
    summary: "List, create, open, and remove workspace git worktrees.",
    usage: "oppi worktree <subcommand> --workspace <workspace> [flags]",
    subcommands: [
      { name: "list", summary: "list discovered and Oppi-managed worktrees" },
      {
        name: "get <worktree>",
        summary: "show one worktree by id or name; main is the default checkout",
      },
      { name: "create", summary: "create an Oppi-managed worktree under OPPI_DATA_DIR" },
      { name: "open", summary: "resolve an existing worktree by branch or path" },
      { name: "status <worktree>", summary: "show worktree metadata and git status" },
      { name: "preview <worktree>", summary: "preview integration into a target branch" },
      { name: "remove <worktree>", summary: "remove an Oppi-managed worktree" },
    ],
    flags: [
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "workspace id or unique name",
        required: true,
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "New worktrees are created under OPPI_DATA_DIR/worktrees/<workspaceId>/.",
      "Project-local .pi/worktrees entries remain discoverable, but remove only touches Oppi-managed data-dir worktrees.",
    ],
    examples: [
      { command: "oppi worktree list --workspace ws_123" },
      { command: "oppi worktree create --workspace ws_123 --branch feature/foo --json" },
      {
        command:
          "oppi worktree preview wt_feature-foo-abc12345 --workspace ws_123 --into main --json",
      },
      { command: "oppi worktree remove wt_feature-foo-abc12345 --workspace ws_123 --json" },
    ],
  },
  {
    path: ["worktree", "list"],
    title: "List worktrees",
    summary: "List discovered worktrees for one workspace.",
    usage: "oppi worktree list --workspace <workspace> [--json]",
    flags: [
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "workspace id or unique name",
        required: true,
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [{ command: "oppi worktree list --workspace ws_123" }],
  },
  {
    path: ["worktree", "get"],
    title: "Get worktree",
    summary: "Show one discovered worktree by id or name.",
    usage: "oppi worktree get <worktree> --workspace <workspace> [--json]",
    arguments: [
      { name: "<worktree>", summary: "worktree id or name; main is the primary checkout" },
    ],
    flags: [
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "workspace id or unique name",
        required: true,
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [{ command: "oppi worktree get main --workspace ws_123 --json" }],
  },
  {
    path: ["worktree", "create"],
    title: "Create worktree",
    summary: "Create an Oppi-managed git worktree under OPPI_DATA_DIR.",
    usage: "oppi worktree create --workspace <workspace> --branch <branch> [--base <ref>] [--json]",
    flags: [
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "workspace id or unique name",
        required: true,
      },
      {
        name: "--branch",
        value: "<branch>",
        summary: "branch to create or check out",
        required: true,
      },
      { name: "--base", value: "<ref>", summary: "base ref for a new branch; defaults to HEAD" },
      {
        name: "--path",
        value: "<path>",
        summary: "optional direct child path under OPPI_DATA_DIR/worktrees/<workspaceId>",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "If the branch already exists, Oppi checks out that branch in a new worktree.",
      "Session history can remain after a worktree is removed. The worktree id stays reserved only while sessions are still bound to it.",
      "Custom paths are rejected unless they stay inside the Oppi-managed data-dir root.",
    ],
    examples: [
      { command: "oppi worktree create --workspace ws_123 --branch feature/foo --json" },
      { command: "oppi worktree create --workspace oppi --branch fix/crash --base main" },
    ],
  },
  {
    path: ["worktree", "open"],
    title: "Open worktree",
    summary: "Resolve an existing worktree by branch or path.",
    usage:
      "oppi worktree open --workspace <workspace> (--branch <branch> | --path <path>) [--json]",
    flags: [
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "workspace id or unique name",
        required: true,
      },
      { name: "--branch", value: "<branch>", summary: "existing branch name" },
      { name: "--path", value: "<path>", summary: "existing worktree path" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [{ command: "oppi worktree open --workspace ws_123 --branch feature/foo --json" }],
  },
  {
    path: ["worktree", "status"],
    title: "Worktree status",
    summary: "Show worktree metadata and git status without changing files.",
    usage: "oppi worktree status <worktree> --workspace <workspace> [--json]",
    arguments: [{ name: "<worktree>", summary: "worktree id" }],
    flags: [
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "workspace id or unique name",
        required: true,
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [{ command: "oppi worktree status wt_feature-foo-abc12345 --workspace ws_123" }],
  },
  {
    path: ["worktree", "preview"],
    title: "Preview worktree integration",
    summary: "Preview commits, changed files, fast-forward status, and conflicts before merging.",
    usage: "oppi worktree preview <worktree> --workspace <workspace> --into <branch> [--json]",
    arguments: [{ name: "<worktree>", summary: "source worktree id" }],
    flags: [
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "workspace id or unique name",
        required: true,
      },
      { name: "--into", value: "<branch>", summary: "target branch or ref", required: true },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Preview is read-only and is the command agents should run before asking to complete or remove a worktree.",
    ],
    examples: [
      {
        command:
          "oppi worktree preview wt_feature-foo-abc12345 --workspace ws_123 --into main --json",
      },
    ],
  },
  {
    path: ["worktree", "remove"],
    title: "Remove worktree",
    summary: "Remove an Oppi-managed data-dir worktree.",
    usage: "oppi worktree remove <worktree> --workspace <workspace> [--force] [--json]",
    arguments: [{ name: "<worktree>", summary: "Oppi-managed worktree id" }],
    flags: [
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "workspace id or unique name",
        required: true,
      },
      { name: "--force", summary: "allow removing dirty worktrees" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Remove keeps session history, but refuses the main checkout, project-local .pi/worktrees entries, and worktrees with active sessions.",
      "A worktree id stays reserved only while sessions are still bound to it. Idle sessions continue on Main after their worktree is gone; a subagent stays bound to its worktree, and oppi session resume recreates it at the same path.",
    ],
    examples: [{ command: "oppi worktree remove wt_feature-foo-abc12345 --workspace ws_123" }],
  },
  {
    path: ["wait"],
    title: "Wait",
    summary: "Poll session state until a condition is true.",
    usage: "oppi wait session <id> --status <status> [flags]",
    subcommands: [{ name: "session <id>", summary: "wait for a session status" }],
    flags: [
      { name: "--status", value: "<status>", summary: "target status; defaults to stopped" },
      {
        name: "--timeout",
        value: "<duration>",
        summary: "maximum wait such as 900, 30s, or 5m; bare numbers are seconds",
      },
      {
        name: "--poll",
        value: "<duration>",
        summary: "poll interval such as 1 or 500ms; bare numbers are seconds (default 1s)",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [
      { command: "oppi wait session 11111111-1111-4111-8111-111111111111 --status stopped --json" },
    ],
  },
  {
    path: ["wait", "session"],
    title: "Wait for a session",
    summary: "Poll one session until its status matches.",
    usage: "oppi wait session <id> --status <status> [--timeout <duration>] [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [
      { name: "--status", value: "<status>", summary: "target status; defaults to stopped" },
      {
        name: "--timeout",
        value: "<duration>",
        summary: "maximum wait such as 900, 30s, or 10m; bare numbers are seconds",
      },
      {
        name: "--poll",
        value: "<duration>",
        summary: "poll interval such as 1 or 500ms; bare numbers are seconds (default 1s)",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [
      {
        command:
          "oppi wait session 11111111-1111-4111-8111-111111111111 --status stopped --timeout 10m --json",
      },
    ],
  },
  {
    path: ["schedule"],
    title: "Schedules",
    summary: "Schedules run Oppi actions later, repeatedly, or from a cron expression.",
    usage: "oppi schedule <subcommand> [flags]",
    description: [
      "A schedule stores a trigger plus a new-session or existing-session action.",
      "New-session schedules can use an explicit model or a saved Agent; manual and automatic runs keep history for inspection.",
    ],
    subcommands: [
      { name: "list", summary: "list schedules" },
      { name: "get <id>", summary: "show one schedule" },
      { name: "create", summary: "create a new-session or existing-session schedule" },
      { name: "update <id>", summary: "patch a schedule from a JSON definition" },
      { name: "run <id>", summary: "run a schedule now" },
      { name: "runs <id>", summary: "show run history for a schedule" },
      { name: "pause <id>", summary: "pause future automatic runs" },
      { name: "resume <id>", summary: "resume automatic runs" },
      { name: "archive <id>", summary: "archive a schedule" },
      { name: "restore <id>", summary: "restore an archived schedule as active" },
    ],
    notes: ["Run 'oppi schedule create --help' for exact creation flags."],
    examples: [
      {
        command: 'oppi schedule create --workspace ws_123 --prompt "Check tests" --every 1h',
      },
      { command: "oppi schedule run sch_123 --request-id retry-001" },
      { command: "oppi schedule runs sch_123 --json" },
    ],
  },
  {
    path: ["schedule", "create"],
    title: "Create a schedule",
    summary: "Create a schedule that launches a new workspace session when its trigger fires.",
    usage:
      "oppi schedule create (--workspace <workspace> | --session <session>) --prompt <text> (--at <iso> | --every <duration> | --cron <expr>) [flags]",
    flags: [
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "workspace id or unique name to launch in",
      },
      {
        name: "--session",
        value: "<session>",
        summary: "existing session id or unique prefix to send future prompts to",
      },
      {
        name: "--prompt",
        value: "<text>",
        summary: "prompt sent when the schedule runs",
        required: true,
      },
      { name: "--at", value: "<iso>", summary: "run once at an ISO timestamp" },
      { name: "--every", value: "<duration>", summary: "repeat interval such as 15m, 1h, or 1d" },
      { name: "--cron", value: "<expr>", summary: "cron expression for repeated runs" },
      { name: "--tz", value: "<zone>", summary: "IANA time zone; defaults to the local zone" },
      { name: "--name", value: "<text>", summary: "schedule and launched-session name" },
      {
        name: "--model",
        value: "<model>",
        summary: "model override; fuzzy-matched against enabled Pi models",
      },
      {
        name: "--agent",
        value: "<agent>",
        summary: "saved Agent id/name for new-session schedules",
      },
      { name: "--worktree", value: "<id>", summary: "workspace worktree id" },
      {
        name: "--engine",
        value: "<classic|durable>",
        summary:
          "engine of new-session schedules; default is the server's at each run: durable while Durable Sessions is on, else classic",
      },
      {
        name: "--idempotency-key",
        value: "<key>",
        summary:
          "replaying the same create with this key returns the schedule it created; needs --name",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Pass @- to --prompt to read the prompt from stdin.",
      "Choose exactly one trigger flag: --at, --every, or --cron.",
      "Choose exactly one target flag: --workspace or --session.",
      "Use --agent only with --workspace; existing-session schedules send prompts to the selected session.",
      "Run history is available with 'oppi schedule runs <id>'.",
      "Manual runs are idempotent when you reuse 'oppi schedule run <id> --request-id <key>'; automatic runs use their schedule slot as the idempotency key.",
      "--model accepts exact provider/model IDs or fuzzy text like sonnet; it resolves against /models, which is filtered by Pi enabledModels.",
    ],
    examples: [
      {
        command:
          'oppi schedule create --workspace ws_123 --prompt "Summarize overnight failures" --at 2026-06-29T09:00:00Z',
      },
      {
        command:
          'oppi schedule create --workspace ws_123 --prompt "Run npm test" --every 1h --name "Hourly test check"',
      },
      {
        command:
          'oppi schedule create --workspace ws_123 --prompt "Prepare Monday status" --cron "0 9 * * 1" --tz America/Los_Angeles',
      },
    ],
  },
  {
    path: ["schedule", "list"],
    title: "List schedules",
    summary: "List configured schedules.",
    usage:
      "oppi schedule list [--workspace <workspace>] [--session <session>] [--agent <agent>] [--json]",
    flags: [
      { name: "--workspace", value: "<workspace>", summary: "filter by workspace id or name" },
      {
        name: "--session",
        value: "<session>",
        summary: "filter by existing-session id or unique prefix",
      },
      { name: "--agent", value: "<agent>", summary: "filter by saved Agent id" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [
      { command: "oppi schedule list" },
      { command: "oppi schedule list --agent Reviewer --json" },
    ],
  },
  {
    path: ["schedule", "get"],
    title: "Get schedule",
    summary: "Show one schedule by id.",
    usage: "oppi schedule get <id> [--json]",
    arguments: [{ name: "<id>", summary: "schedule id" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi schedule get sch_123" }],
  },
  {
    path: ["schedule", "update"],
    title: "Update schedule",
    summary: "Patch a schedule from a definition or a focused model update.",
    usage:
      "oppi schedule update <id> (--definition <file> | --definition-json <json-object> | --model <model> | --clear-model) [--json]",
    arguments: [{ name: "<id>", summary: "schedule id" }],
    flags: [
      {
        name: "--definition",
        value: "<file>",
        summary: "JSON object with schedule fields to patch",
      },
      {
        name: "--definition-json",
        value: "<json-object>",
        summary: "inline JSON Merge Patch object; maximum 65536 bytes",
      },
      { name: "--model", value: "<model>", summary: "update a new-session schedule model" },
      {
        name: "--clear-model",
        summary: "remove the explicit new-session model so the Agent or Pi default applies",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Choose one update input. Omitted fields are unchanged; in definition JSON, null clears optional action fields.",
      "Action type changes require a complete action definition.",
    ],
    examples: [
      { command: "oppi schedule update sch_123 --model ds4/deepseek-v4-flash --json" },
      { command: "oppi schedule update sch_123 --clear-model --json" },
      {
        command: `oppi schedule update sch_123 --definition-json '{"action":{"model":"ds4/deepseek-v4-flash"}}' --json`,
      },
    ],
  },
  {
    path: ["schedule", "run"],
    title: "Run schedule",
    summary: "Create or reuse a manual run for a schedule and dispatch it now.",
    usage: "oppi schedule run <id> [--request-id <key>] [--json]",
    arguments: [{ name: "<id>", summary: "schedule id" }],
    flags: [
      {
        name: "--request-id",
        value: "<key>",
        summary: "manual-run idempotency key; defaults to the current timestamp",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Manual runs are idempotent by schedule id plus --request-id.",
      "Reuse the same --request-id when retrying after a timeout or network failure.",
    ],
    examples: [
      { command: "oppi schedule run sch_123" },
      { command: "oppi schedule run sch_123 --request-id deploy-check-001 --json" },
    ],
  },
  {
    path: ["schedule", "runs"],
    title: "Schedule run history",
    summary: "Show run history for a schedule.",
    usage: "oppi schedule runs <id> [--limit <count>] [--json]",
    arguments: [{ name: "<id>", summary: "schedule id" }],
    flags: [
      { name: "--limit", value: "<count>", summary: "maximum runs to return" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [{ command: "oppi schedule runs sch_123" }],
  },
  {
    path: ["schedule", "pause"],
    title: "Pause schedule",
    summary: "Pause future automatic runs for a schedule.",
    usage: "oppi schedule pause <id> [--json]",
    arguments: [{ name: "<id>", summary: "schedule id" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi schedule pause sch_123" }],
  },
  {
    path: ["schedule", "resume"],
    title: "Resume schedule",
    summary: "Resume automatic runs for a paused schedule.",
    usage: "oppi schedule resume <id> [--json]",
    arguments: [{ name: "<id>", summary: "schedule id" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi schedule resume sch_123" }],
  },
  {
    path: ["schedule", "archive"],
    title: "Archive schedule",
    summary: "Archive a schedule so it no longer runs automatically.",
    usage: "oppi schedule archive <id> [--json]",
    arguments: [{ name: "<id>", summary: "schedule id" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi schedule archive sch_123" }],
  },
  {
    path: ["schedule", "restore"],
    title: "Restore schedule",
    summary: "Restore an archived schedule and activate future automatic runs.",
    usage: "oppi schedule restore <id> [--json]",
    arguments: [{ name: "<id>", summary: "schedule id" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi schedule restore sch_123" }],
  },
  {
    path: ["session"],
    title: "Sessions",
    summary:
      "List, launch, import, inspect, steer, wait, resume, fork, and stop Oppi sessions through the local server API.",
    usage: "oppi session <subcommand> [flags]",
    subcommands: [
      { name: "list", summary: "list sessions" },
      { name: "get <id>", summary: "show session metadata" },
      { name: "create", summary: "launch a workspace session" },
      { name: "import <path-or-local-id>", summary: "import a terminal Pi session" },
      { name: "send <id>", summary: "send text; steer a busy turn or queue a follow-up" },
      { name: "abort <id>", summary: "abort the current turn" },
      { name: "wait <id...>", summary: "block until idle or attention" },
      { name: "read <id>", summary: "show trace entries (optional --tail)" },
      { name: "events <id>", summary: "read live catch-up events" },
      { name: "trace <id>", summary: "show trace entries (optional --include)" },
      { name: "search <query>", summary: "search session content" },
      { name: "inspect <id>", summary: "inspect selected turns from a session trace" },
      { name: "stop <id>", summary: "stop a session" },
      { name: "dismiss <id>", summary: "clear the error a session stopped on" },
      { name: "resume <id>", summary: "resume a stopped session" },
      { name: "fork <id>", summary: "fork a session from a trace entry" },
      { name: "delete <id>", summary: "delete a session" },
      { name: "tool-output <id> <tool>", summary: "show stored tool output" },
      { name: "trace-page <id>", summary: "show paged trace entries" },
      { name: "trace-outline <id>", summary: "show a trace outline" },
    ],
    notes: [
      "Session targets accept a unique Session.id prefix, like official Pi --session. Example: oppi session inspect 11111111. Ambiguous prefixes fail. JSON and oppi://session/ stay the full UUID.",
      "Plain 'send' prompts an idle session and steers a busy session at the next turn boundary; use '--follow-up' to wait until current work finishes.",
      "Orchestrate with 'wait <id>' to block until a session is idle or needs attention.",
      "Inspect history progressively: 'inspect <id> --view summary' for counts, '--view outline' to choose turns, then '--view messages' or '--view tools'.",
    ],
    examples: [
      { command: "oppi session wait 11111111-1111-4111-8111-111111111111 --for idle" },
      {
        command:
          'oppi session send 11111111-1111-4111-8111-111111111111 --text "focus on the failing test"',
      },
      { command: "oppi session inspect 11111111-1111-4111-8111-111111111111 --view outline" },
    ],
  },
  {
    path: ["session", "list"],
    title: "List sessions",
    summary:
      "List app-style session rows, optionally filtered by workspace, worktree, Agent, status, or limit.",
    usage:
      "oppi session list [--workspace <workspace>] [--worktree <worktree>] [--agent <agent>] [--since <time>] [--until <time>] [--json]",
    flags: [
      { name: "--workspace", value: "<workspace>", summary: "workspace id or unique name" },
      { name: "--worktree", value: "<worktree>", summary: "worktree id" },
      { name: "--agent", value: "<agent>", summary: "filter by saved Agent id" },
      {
        name: "--status",
        value: "<status>",
        summary: "active, stopped, or a concrete session status",
      },
      { name: "--limit", value: "<count>", summary: "maximum sessions to return" },
      {
        name: "--since",
        value: "<time>",
        summary: "filter to sessions active at or after this time",
      },
      {
        name: "--until",
        value: "<time>",
        summary: "filter to sessions active at or before this time",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Without --workspace, this uses the same recent cross-workspace projection as the app home view.",
      "With --workspace, this uses the workspace session-list projection and includes importable local Pi TUI sessions.",
      "JSON rows for importable local sessions include pi_session_id, which 'oppi session import' accepts in place of the file path.",
      "Time bounds accept epoch milliseconds, ISO timestamps, local-calendar YYYY-MM-DD dates, or relative ages such as 20m, 36h, and 2d (now minus that duration); --until YYYY-MM-DD includes the whole day.",
      "An explicit --since or --until replaces the default three-day stopped-session window.",
    ],
    examples: [{ command: "oppi session list --workspace ws_123 --json" }],
  },
  {
    path: ["session", "get"],
    title: "Get session",
    summary: "Show session metadata without dumping transcript or trace entries.",
    usage: "oppi session get <id> [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi session get 11111111-1111-4111-8111-111111111111 --json" }],
  },
  {
    path: ["session", "send"],
    title: "Send to session",
    summary: "Prompt an idle session, steer a busy session, or queue a follow-up.",
    usage: "oppi session send <id> --text <text> [--steer | --follow-up] [--turn-id <id>] [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [
      { name: "--text", value: "<text>", summary: "message text to send", required: true },
      { name: "--steer", summary: "steer a busy session at the next turn boundary (default)" },
      {
        name: "--follow-up",
        summary: "queue behind a busy session's current work; an idle session is prompted now",
      },
      {
        name: "--turn-id",
        value: "<id>",
        summary: "caller-chosen turn id; resending the same text with it is the same turn",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Pass @- to --text to read the message from stdin.",
      "When a managed session is the caller, send prefixes the text with `This is a message from session <caller-id>:` so the target can inspect that source session. Do not type the prefix yourself.",
      "Without a delivery flag, send prompts an idle session and steers a busy session after its current tool calls, before the next model turn.",
      "Use --follow-up for work that should begin only after the agent finishes its current work. If the session is idle, it starts immediately.",
    ],
    examples: [
      {
        command:
          'oppi session send 11111111-1111-4111-8111-111111111111 --text "Focus on the failing test"',
      },
      {
        command:
          'oppi session send 11111111-1111-4111-8111-111111111111 --text "Afterward, summarize the fix" --follow-up',
      },
    ],
  },
  {
    path: ["session", "abort"],
    title: "Abort turn",
    summary: "Abort the current streaming turn without stopping the session.",
    usage: "oppi session abort <id> [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: ["Aborts the in-flight turn only; use 'session stop' to end the session."],
    examples: [{ command: "oppi session abort 11111111-1111-4111-8111-111111111111" }],
  },
  {
    path: ["session", "wait"],
    title: "Wait for a session",
    summary:
      "Block until one or more sessions are idle or need attention, then print the terminal state.",
    usage:
      "oppi session wait <id...> [--for idle|attention|either] [--all] [--poll <duration>] [--summary-every <duration>] [--timeout <duration>] [--program-status] [--json]",
    arguments: [{ name: "<id...>", summary: "one or more session ids or unique prefixes" }],
    flags: [
      {
        name: "--for",
        aliases: ["--until"],
        value: "<condition>",
        summary: "idle, attention, or either (default either)",
      },
      {
        name: "--all",
        summary: "require every listed session to meet --for (default any)",
      },
      {
        name: "--timeout",
        value: "<duration>",
        summary: "max wait such as 900, 30s, or 4m; bare numbers are seconds (default 4m)",
      },
      {
        name: "--poll",
        aliases: ["--interval"],
        value: "<duration>",
        summary: "how often to check session state; default 2s from turn TTFT p50/2",
      },
      {
        name: "--summary-every",
        value: "<duration>",
        summary: "compact heartbeat while still waiting; default 60s; 0 disables",
      },
      {
        name: "--program-status",
        summary:
          "while waiting, report session state to the terminal as OSC 7501 program status (only when stderr or stdout is a TTY); place it after the ids",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "idle means the session's program status is idle, done, or error (not working or blocked), and its lifecycle status is not starting or busy; attention means a dialog needs a reply, including editor dialogs. JSON adds program_status ({ state, kind?, message?, since }) beside the lifecycle status.",
      "--program-status writes OSC 7501 reports: one id is the terminal's root record; several ids are child records (id = UUID without dashes, base64 title). Records are cleared when the wait ends. Nothing is written when no output stream is a terminal.",
      "One id keeps the single-session JSON envelope. Several ids resolve on the first match unless --all is set.",
      "Wait never streams transitions. It polls quietly and may print a compact still-waiting summary. JSON stays one envelope and includes progress[] when heartbeats fired.",
      'If --timeout fires first, JSON stays ok with timed_out: true, code: "wait_timeout", and the last snapshot. That means still working, not a failed wait. Default 4m is just under a 5m prompt-cache TTL so the parent can take a model turn.',
      "Defaults come from 14-day server telemetry: poll 2s ≈ half of turn TTFT p50 (4.3s); heartbeat 60s ≈ a quarter of turn duration p50 (236s). Override per call. See .internal/reports/session-wait-poll-defaults-2026-08-19.md.",
    ],
    examples: [
      { command: "oppi session wait 11111111-1111-4111-8111-111111111111 --for idle --json" },
      {
        command:
          "oppi session wait 11111111-1111-4111-8111-111111111111 22222222-2222-4222-8222-222222222222 --for idle --all --timeout 20m",
      },
    ],
  },
  {
    path: ["session", "read"],
    title: "Read session trace",
    summary: "Read trace entries for a session, optionally tailed with --tail.",
    usage: "oppi session read <id> [--tail <count>] [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [
      { name: "--tail", value: "<count>", summary: "return only the last trace entries" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [
      { command: "oppi session read 11111111-1111-4111-8111-111111111111 --tail 50 --json" },
    ],
  },
  {
    path: ["session", "events"],
    title: "Session events",
    summary: "Read live catch-up events for an active session.",
    usage: "oppi session events <id> [--since <cursor>] [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [
      { name: "--since", value: "<cursor>", summary: "event sequence cursor" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [
      { command: "oppi session events 11111111-1111-4111-8111-111111111111 --since 42 --json" },
    ],
  },
  {
    path: ["session", "trace"],
    title: "Session trace",
    summary: "Read trace entries for a session, optionally filtered with --include.",
    usage: "oppi session trace <id> [--include <parts>] [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [
      { name: "--include", value: "<parts>", summary: "trace parts such as summary,tools" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [
      {
        command:
          "oppi session trace 11111111-1111-4111-8111-111111111111 --include summary,tools --json",
      },
    ],
  },
  {
    path: ["session", "stop"],
    title: "Stop session",
    summary: "Stop a session through the local API.",
    usage: "oppi session stop <id> [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi session stop 11111111-1111-4111-8111-111111111111 --json" }],
  },
  {
    path: ["session", "dismiss"],
    title: "Dismiss session error",
    summary: "Clear the error a session's last run ended on, so it reads idle.",
    usage: "oppi session dismiss <id> [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "A session keeps the first line of the error it stopped on, and lists under Your Turn, until it is dismissed. Stopping a session dismisses its error too. A session without an error is left as it is.",
    ],
    examples: [{ command: "oppi session dismiss 11111111-1111-4111-8111-111111111111 --json" }],
  },
  {
    path: ["session", "search"],
    title: "Search sessions",
    summary: "Search indexed session content.",
    usage:
      "oppi session search [query] [--workspace <workspace>|--all] [--since <time>] [--until <time>] [--limit <count>] [--json]",
    arguments: [{ name: "[query]", summary: "search query text" }],
    flags: [
      { name: "--query", value: "<text>", summary: "search query text" },
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "filter by workspace id or name; defaults to cwd inference",
      },
      { name: "--all", summary: "search across all workspaces instead of inferring from cwd" },
      {
        name: "--since",
        value: "<time>",
        summary: "filter to sessions updated at or after this time",
      },
      {
        name: "--until",
        value: "<time>",
        summary: "filter to sessions updated at or before this time",
      },
      { name: "--limit", value: "<count>", summary: "maximum results to return" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Without --workspace or --all, the CLI infers the workspace from the current directory.",
      "With a query, results sort by weighted full-text relevance with a small recency boost.",
      "With --since/--until and no query, results sort by updated_at descending.",
      "Time bounds accept epoch milliseconds, ISO timestamps, local-calendar YYYY-MM-DD dates, or relative ages such as 20m, 36h, and 2d (now minus that duration).",
    ],
    examples: [{ command: "oppi session search tests --workspace ws_123 --since 2d --json" }],
  },
  {
    path: ["session", "inspect"],
    title: "Inspect session",
    summary: "Inspect selected turns without dumping the full session trace.",
    usage: "oppi session inspect <id> [--turns <spec>] [--view <view>] [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [
      {
        name: "--turns",
        aliases: ["--turn"],
        value: "<spec>",
        summary: "all, last, one turn, a range, or comma-separated turns",
      },
      {
        name: "--view",
        value: "<view>",
        summary: "overview, outline, response, messages, summary, or tools",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Without --view, inspect shows a compact outline.",
      "Use summary for counts, response for the latest assistant response, or messages/tools for selected turns.",
    ],
    examples: [
      {
        command: "oppi session inspect 11111111-1111-4111-8111-111111111111 --view summary --json",
      },
      {
        command: "oppi session inspect 11111111-1111-4111-8111-111111111111 --view outline --json",
      },
      { command: "oppi session inspect 11111111-1111-4111-8111-111111111111 --view response" },
      {
        command:
          "oppi session inspect 11111111-1111-4111-8111-111111111111 --turns 3-7 --view messages --json",
      },
    ],
  },
  {
    path: ["session", "resume"],
    title: "Resume session",
    summary: "Resume a stopped workspace session through the local API.",
    usage: "oppi session resume <id> [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "When the session's worktree was removed: a subagent's worktree is recreated at the same path, on its branch when that still exists, else on a new branch of that name from the commit it landed as or from the main checkout's HEAD, and the agent is told. Any other session continues on the main checkout (rebound: true).",
    ],
    examples: [{ command: "oppi session resume 11111111-1111-4111-8111-111111111111 --json" }],
  },
  {
    path: ["session", "fork"],
    title: "Fork session",
    summary: "Fork a session from a trace entry.",
    usage: "oppi session fork <id> --entry <entry-id> [--name <text>] [--json]",
    arguments: [{ name: "<id>", summary: "source session id or unique prefix" }],
    flags: [
      {
        name: "--entry",
        value: "<entry-id>",
        summary: "trace entry id to fork from",
        required: true,
      },
      { name: "--name", value: "<text>", summary: "forked session name" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [
      { command: "oppi session fork 11111111-1111-4111-8111-111111111111 --entry turn-42 --json" },
    ],
  },
  {
    path: ["session", "delete"],
    title: "Delete session",
    summary: "Delete a session through the workspace session API.",
    usage: "oppi session delete <id> [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi session delete 11111111-1111-4111-8111-111111111111 --json" }],
  },
  {
    path: ["session", "tool-output"],
    title: "Session tool output",
    summary: "Show stored output for one tool call.",
    usage: "oppi session tool-output <id> <tool-call-id> [--json]",
    arguments: [
      { name: "<id>", summary: "session id or unique prefix" },
      { name: "<tool-call-id>", summary: "tool call id" },
    ],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [
      { command: "oppi session tool-output 11111111-1111-4111-8111-111111111111 call_123 --json" },
    ],
  },
  {
    path: ["session", "trace-page"],
    title: "Session trace page",
    summary: "Read a bounded trace page for a session.",
    usage: "oppi session trace-page <id> [--cursor <cursor>] [--around-entry <entry-id>] [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [
      { name: "--cursor", value: "<cursor>", summary: "trace page cursor" },
      { name: "--around-entry", value: "<entry-id>", summary: "center the page around an entry" },
      { name: "--target-events", value: "<count>", summary: "target event count" },
      { name: "--preview-bytes", value: "<count>", summary: "tool-output preview byte budget" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [
      {
        command:
          "oppi session trace-page 11111111-1111-4111-8111-111111111111 --target-events 80 --json",
      },
    ],
  },
  {
    path: ["session", "trace-outline"],
    title: "Session trace outline",
    summary: "Read a compact, jumpable event index for a session without full tool output.",
    usage: "oppi session trace-outline <id> [--json]",
    arguments: [{ name: "<id>", summary: "session id or unique prefix" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "This is a low-level entry index, not a turn summary; large sessions can still return many rows.",
      "Start with 'oppi session inspect <id> --view outline' unless exact entry ids are needed.",
      "Pass an entry id to 'trace-page --around-entry' for bounded surrounding detail.",
    ],
    examples: [
      {
        command: "oppi session inspect 11111111-1111-4111-8111-111111111111 --view outline --json",
      },
      { command: "oppi session trace-outline 11111111-1111-4111-8111-111111111111 --json" },
    ],
  },
  {
    path: ["agent"],
    title: "Saved Agents",
    summary: "Create, inspect, update, archive, and launch reusable Agent definitions.",
    usage: "oppi agent <subcommand> [flags]",
    subcommands: [
      { name: "list", summary: "list saved Agents" },
      { name: "get <agent>", summary: "show one saved Agent by id or unique name" },
      {
        name: "create",
        summary: "create a saved Agent from flags and optional file or inline JSON",
      },
      {
        name: "update <agent>",
        summary: "patch a saved Agent from flags and optional file or inline JSON",
      },
      { name: "archive <agent>", summary: "archive a saved Agent" },
    ],
    notes: [
      "Agent definitions are target-agnostic; workspace/worktree/cwd are launch inputs, not stored Agent fields.",
      "AgentDefinition top-level keys: name, icon, description, instructions, capabilities, context, sessionDefaults, launchConstraints. Anything else is rejected.",
      "Launch-only keys are forbidden in definitions: target, workspaceId, worktreeId, cwd, schedule, attachments, images.",
      "capabilities states what the Agent may do: its Pi tools by name (read, bash, edit, write, codemode, a tool an extension registers off), ask/notify/subagent, plugins by name, and mcp servers with all or some of their tools. context names Skills and the two context toggles. A bare Agent is plain Pi: ask, notify, subagent and session history are off until set true, and omitted plugins or mcp mean none, Oppi's built-in feature plugins (background-jobs, oppi-sql-explorer) included. Omitted tools follow the Pi Tools setting and omitted Skills follow Pi discovery.",
      "Use 'oppi session create --agent <agent> --workspace <workspace> --prompt <text>' to launch a saved Agent.",
    ],
    examples: [
      {
        command: 'oppi agent create --name Reviewer --instructions "Review diffs" --json',
      },
      { command: 'oppi session create --agent Reviewer --workspace ws_123 --prompt "Review this"' },
      { command: "oppi agent create --name Reviewer --definition ./agent.json --json" },
    ],
  },
  {
    path: ["agent", "list"],
    title: "List saved Agents",
    summary: "List active saved Agent definitions.",
    usage: "oppi agent list [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi agent list --json" }],
  },
  {
    path: ["agent", "get"],
    title: "Get saved Agent",
    summary: "Show one saved Agent by agent id or unique name.",
    usage: "oppi agent get <agent> [--json]",
    arguments: [{ name: "<agent>", summary: "agent id or unique name" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "Human output is metadata (id, name, status, version).",
      "For the full definition, run `oppi agent get <agent> --json`.",
    ],
    examples: [
      { command: "oppi agent get Reviewer" },
      { command: "oppi agent get Reviewer --json" },
    ],
  },
  {
    path: ["agent", "create"],
    title: "Create saved Agent",
    summary: "Create a saved Agent from first-class flags and optional file or inline JSON.",
    usage:
      "oppi agent create [--name <name>] [--description <text>] [--icon <text> | --icon-image <file>] [--instructions <text> | --instructions-file <file>] [--instructions-mode <append|replace>] [--tools <all|none|csv>] [--ask | --no-ask] [--notify | --no-notify] [--subagent | --no-subagent] [--plugins <none|csv>] [--mcp <none|csv>] [--skills <all|csv>] [--context-files | --no-context-files] [--session-history | --no-session-history] [--chat-style <full|chat|default>] [--allowed-workspaces <csv>] [--required-runtime <host|sandbox>] [--required-engine durable] [--definition <file> | --definition-json <json-object>] [--model <model[:thinking]>] [--thinking <level>] [--idempotency-key <key>] [--json]",
    flags: [
      {
        name: "--name",
        aliases: ["-n"],
        value: "<name>",
        summary: "Agent display name; overrides definition.name",
      },
      { name: "--description", value: "<text>", summary: "Agent description" },
      {
        name: "--icon",
        value: "<text>",
        summary: "default, one Unicode emoji, or an SF Symbol name",
      },
      {
        name: "--icon-image",
        value: "<file>",
        summary: "PNG or WebP file on this host (at most 1 MiB) as the icon",
      },
      {
        name: "--instructions",
        value: "<text>",
        summary: "writes instructions.text; mutually exclusive with --instructions-file",
      },
      {
        name: "--instructions-file",
        value: "<file>",
        summary: "read instructions.text from a file",
      },
      {
        name: "--instructions-mode",
        value: "<append|replace>",
        summary: "writes instructions.mode; defaults to append when creating from text or file",
      },
      {
        name: "--tools",
        value: "<all|none|csv>",
        summary:
          "writes capabilities.tools; all follows the Pi Tools setting, none is no Pi tool, a CSV is that set",
      },
      {
        name: "--clear-tools",
        summary: "sets capabilities.tools null, following the Pi Tools setting again",
      },
      {
        name: "--ask",
        summary: "writes capabilities.ask=true; --no-ask turns questions to the person off",
      },
      {
        name: "--notify",
        summary: "writes capabilities.notify=true; --no-notify stops result pushes",
      },
      {
        name: "--subagent",
        summary: "writes capabilities.subagent=true; --no-subagent stops child sessions",
      },
      {
        name: "--plugins",
        value: "<none|csv>",
        summary:
          "writes capabilities.plugins (plugin names, Oppi's built-in feature plugins included); none for no plugin",
      },
      {
        name: "--mcp",
        value: "<none|csv>",
        summary: "writes capabilities.mcp (whole MCP servers by name); none for no server",
      },
      {
        name: "--skills",
        value: "<all|csv>",
        summary: "writes context.skills (Skill names); all or an empty value clears it",
      },
      {
        name: "--context-files",
        summary: "writes context.contextFiles=true; --no-context-files stops AGENTS.md",
      },
      {
        name: "--session-history",
        summary: "writes context.sessionHistory=true; --no-session-history seals the Agent",
      },
      {
        name: "--chat-style",
        value: "<full|chat|default>",
        summary:
          "writes chatStyle: how this Agent's chats look in the app; default follows the app setting",
      },
      {
        name: "--allowed-workspaces",
        value: "<csv>",
        summary: "writes launchConstraints.allowedWorkspaceIds (workspace IDs); must not be empty",
      },
      {
        name: "--required-runtime",
        value: "<host|sandbox>",
        summary: "writes launchConstraints.requiredRuntime",
      },
      {
        name: "--required-engine",
        value: "durable",
        summary: "writes launchConstraints.requiredEngine",
      },
      { name: "--definition", value: "<file>", summary: "JSON AgentDefinition fields" },
      {
        name: "--definition-json",
        value: "<json-object>",
        summary: "inline JSON AgentDefinition fields; maximum 65536 bytes",
      },
      {
        name: "--model",
        value: "<model[:thinking]>",
        summary: "writes sessionDefaults.model; optional :thinking suffix",
      },
      {
        name: "--thinking",
        value: "<level>",
        summary: `writes sessionDefaults.thinkingLevel: ${THINKING_LEVELS.join(", ")}; wins over --model :thinking`,
      },
      {
        name: "--idempotency-key",
        value: "<key>",
        summary: "make retries create at most one Agent; a replay returns the existing Agent",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "With --idempotency-key, replaying the same create request returns the Agent the key already created and creates nothing. Reusing the key with a different definition fails with code AGENT_IDEMPOTENCY_CONFLICT.",
      "Choose at most one of --definition or --definition-json; --name or definition.name is required. JSON is bulk/round-trip; first-class flags cover native-editor fields.",
      "--model and --thinking write sessionDefaults and overlay the same keys from --definition / --definition-json; --thinking wins over a --model :thinking suffix.",
      "Allowed AgentDefinition keys: name, icon, description, instructions, sessionDefaults, chatStyle, capabilities, context, launchConstraints.",
      "--chat-style full keeps every tool call and thinking block in the Agent's chats; chat gives them the messaging layout with one pill of folded work per turn; default (or omitted) follows the app's Settings > Chat > Style. It changes how a chat looks, never what the session does.",
      "Forbidden launch-only keys: target, workspaceId, worktreeId, cwd, schedule, attachments, images.",
      "An Agent states capabilities, never Pi wiring: --tools by name, the ask/notify/subagent switches, --plugins by name, and --mcp by server name. Omit --tools for the server's Pi Tools setting; pass none for no Pi tool. Omitted --plugins or --mcp mean none: an Agent reaches only the plugins and servers it names, Oppi's built-in feature plugins (background-jobs, oppi-sql-explorer) included. The ask, notify, subagent and session-history switches are off until turned on.",
      "--skills takes Skill names (a Skill's folder name), not paths: omit it for Pi discovery, pass all to clear a selection. --no-context-files stops the workspace AGENTS.md and prompt from reaching the session; --no-session-history stops history:// and agent:// reads.",
      "--allowed-workspaces writes launchConstraints.allowedWorkspaceIds (workspace IDs) and must not be empty; omit it for any workspace. --required-runtime writes launchConstraints.requiredRuntime.",
      "--required-engine durable writes launchConstraints.requiredEngine: every launch of the Agent (session create, Quick Session, schedules, subagents) runs durable; an omitted --engine becomes durable, --engine classic is refused, and launches fail while durable sessions are off on the server.",
      "Explicit flags override corresponding JSON keys without dropping sibling nested fields. Instructions replace as a whole.",
      "--instructions and --instructions-file are mutually exclusive. --instructions-mode is append or replace and defaults to append when creating from text or file; it requires --instructions, --instructions-file, or instructions.text in the definition JSON.",
      '--icon is default, one Unicode emoji, or an SF Symbol name. --icon-image <file> reads a PNG or WebP of at most 1 MiB from this host, stores it in the server\'s icon store (POST /icon-assets, which checks the bytes), and sets {"kind":"image","assetId":"ia_…"}; a relative path is from the current directory, and ~/ is expanded. WebP may be animated, the only animated icon format; a GIF is refused with a message naming WebP. --icon and --icon-image are mutually exclusive. A Genmoji has no flag: after POST /icon-assets stores its HEIC, set {"kind":"genmoji","assetId":"ia_…","contentDescription":"…"} in definition JSON.',
      'A symbol icon can carry an animation in definition JSON: {"kind":"symbol","name":"sparkles","effect":"bounce"}, where effect is bounce, pulse, breathe, wiggle, or rotate. The app plays it on the Agent\'s page, in the Agents list, and in the icon picker.',
      'A session has what the Agent names: its Pi tools, its plugins, and its MCP servers. A tool subset of one MCP server is written in definition JSON (capabilities.mcp: {"gmail": ["search", "read"]}).',
    ],
    examples: [
      {
        command:
          'oppi agent create --name Reviewer --instructions "Review diffs" --required-runtime sandbox --json',
      },
      {
        command:
          "oppi agent create --name Reviewer --skills <skill-path> --extensions extension_<id> --json",
      },
      { command: "oppi agent create --name Reviewer --definition ./agent.json --json" },
      {
        command: `oppi agent create --definition-json '{"name":"Reviewer","sessionDefaults":{"tools":["read","grep","oppi"]}}' --json`,
      },
    ],
  },
  {
    path: ["agent", "update"],
    title: "Update saved Agent",
    summary: "Patch a saved Agent from first-class flags and optional file or inline JSON.",
    usage:
      "oppi agent update <agent> [--name <name>] [--description <text>] [--clear-description] [--icon <text> | --icon-image <file>] [--clear-icon] [--instructions <text> | --instructions-file <file>] [--instructions-mode <append|replace>] [--clear-instructions] [--tools <all|none|csv>] [--ask | --no-ask] [--notify | --no-notify] [--subagent | --no-subagent] [--plugins <none|csv>] [--clear-plugins] [--mcp <none|csv>] [--clear-mcp] [--skills <all|csv>] [--clear-skills] [--context-files | --no-context-files] [--session-history | --no-session-history] [--chat-style <full|chat|default>] [--allowed-workspaces <csv>] [--clear-allowed-workspaces] [--required-runtime <host|sandbox>] [--clear-required-runtime] [--required-engine durable] [--clear-required-engine] [--definition <file> | --definition-json <json-object>] [--model <model[:thinking]>] [--thinking <level>] [--expected-version <version>] [--json]",
    arguments: [{ name: "<agent>", summary: "agent id or unique name" }],
    flags: [
      {
        name: "--name",
        aliases: ["-n"],
        value: "<name>",
        summary: "overlays definition.name",
      },
      { name: "--description", value: "<text>", summary: "overlays description" },
      {
        name: "--clear-description",
        summary: "sets description null",
      },
      {
        name: "--icon",
        value: "<text>",
        summary: "default, one Unicode emoji, or an SF Symbol name",
      },
      {
        name: "--icon-image",
        value: "<file>",
        summary: "PNG or WebP file on this host (at most 1 MiB) as the icon",
      },
      { name: "--clear-icon", summary: "sets icon null" },
      {
        name: "--instructions",
        value: "<text>",
        summary: "replaces instructions.text; mutually exclusive with --instructions-file",
      },
      {
        name: "--instructions-file",
        value: "<file>",
        summary: "read instructions.text from a file",
      },
      {
        name: "--instructions-mode",
        value: "<append|replace>",
        summary: "replaces instructions.mode; requires text from flags or definition JSON",
      },
      { name: "--clear-instructions", summary: "sets instructions null" },
      {
        name: "--tools",
        value: "<all|none|csv>",
        summary:
          "overlays capabilities.tools; all follows the Pi Tools setting, none is no Pi tool",
      },
      {
        name: "--clear-tools",
        summary: "sets capabilities.tools null",
      },
      { name: "--ask", summary: "sets capabilities.ask true; --no-ask sets it false" },
      { name: "--notify", summary: "sets capabilities.notify true; --no-notify sets it false" },
      {
        name: "--subagent",
        summary: "sets capabilities.subagent true; --no-subagent sets it false",
      },
      {
        name: "--plugins",
        value: "<none|csv>",
        summary: "overlays capabilities.plugins (plugin names); none for no plugin",
      },
      {
        name: "--clear-plugins",
        summary: "sets capabilities.plugins null (no plugin)",
      },
      {
        name: "--mcp",
        value: "<none|csv>",
        summary: "overlays capabilities.mcp (whole MCP servers by name); none for no server",
      },
      {
        name: "--clear-mcp",
        summary: "sets capabilities.mcp null (no server)",
      },
      {
        name: "--skills",
        value: "<all|csv>",
        summary: "overlays context.skills (Skill names)",
      },
      {
        name: "--clear-skills",
        summary: "sets context.skills null (Pi discovery)",
      },
      {
        name: "--context-files",
        summary: "sets context.contextFiles true; --no-context-files sets it false",
      },
      {
        name: "--session-history",
        summary: "sets context.sessionHistory true; --no-session-history sets it false",
      },
      {
        name: "--chat-style",
        value: "<full|chat|default>",
        summary:
          "sets chatStyle: how this Agent's chats look in the app; default clears it to follow the app setting",
      },
      {
        name: "--allowed-workspaces",
        value: "<csv>",
        summary:
          "overlays launchConstraints.allowedWorkspaceIds (workspace IDs); must not be empty",
      },
      {
        name: "--clear-allowed-workspaces",
        summary: "sets launchConstraints.allowedWorkspaceIds null (any)",
      },
      {
        name: "--required-runtime",
        value: "<host|sandbox>",
        summary: "overlays launchConstraints.requiredRuntime",
      },
      {
        name: "--clear-required-runtime",
        summary: "sets launchConstraints.requiredRuntime null (either)",
      },
      {
        name: "--required-engine",
        value: "durable",
        summary: "overlays launchConstraints.requiredEngine",
      },
      {
        name: "--clear-required-engine",
        summary: "sets launchConstraints.requiredEngine null (either engine)",
      },
      {
        name: "--definition",
        value: "<file>",
        summary: "JSON AgentDefinition fields to patch",
      },
      {
        name: "--definition-json",
        value: "<json-object>",
        summary: "inline JSON AgentDefinition fields to patch; maximum 65536 bytes",
      },
      {
        name: "--model",
        value: "<model[:thinking]>",
        summary: "overlays sessionDefaults.model; optional :thinking suffix",
      },
      {
        name: "--thinking",
        value: "<level>",
        summary: `overlays sessionDefaults.thinkingLevel: ${THINKING_LEVELS.join(", ")}; wins over --model :thinking`,
      },
      {
        name: "--expected-version",
        value: "<version>",
        summary: "reject with conflict unless the Agent still has this version",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Choose at most one of --definition or --definition-json; first-class flags can patch without JSON. JSON is bulk/round-trip.",
      "Forbidden launch-only keys: target, workspaceId, worktreeId, cwd, schedule, attachments, images.",
      "Update is a PATCH: omitted fields keep their stored values; nested capabilities, context, sessionDefaults, and launchConstraints merge key by key; JSON null clears a field or nested key.",
      "Run 'oppi agent get <agent>' first, then patch only the changed fields; --expected-version with the reviewed version returns a conflict instead of overwriting newer changes.",
      "--model and --thinking overlay the same sessionDefaults keys from --definition / --definition-json; --thinking wins over a --model :thinking suffix.",
      "--tools, --plugins, --skills, --mcp overlay capabilities/context; --plugins/--skills/--mcp take a CSV or 'none' for [], --skills also 'all' to follow Pi discovery again, and an empty value is refused; the matching --clear-* sets null.",
      "--chat-style full or chat sets the Agent's own chat style, so its chats look that way on every device; default sets null, so they follow the app's Settings > Chat > Style again.",
      "--allowed-workspaces overlays launchConstraints.allowedWorkspaceIds (workspace IDs) and must not be empty; --clear-allowed-workspaces sets null (any). --required-runtime overlays launchConstraints.requiredRuntime; --clear-required-runtime sets null (either). --required-engine durable overlays launchConstraints.requiredEngine, so every launch runs durable and --engine classic is refused; --clear-required-engine sets null (either engine).",
      "Explicit flags override corresponding JSON keys without dropping sibling nested fields. Instructions replace as a whole. --name overlays definition.name.",
      "--instructions and --instructions-file are mutually exclusive. --instructions-mode requires --instructions, --instructions-file, or instructions.text in the definition JSON rather than dropping stored text.",
      "--icon is default, one Unicode emoji, or an SF Symbol name; --icon-image <file> uploads a host image file as the icon, as for create; a Genmoji and a symbol's effect go in definition JSON. Do not combine a value flag with its --clear-* twin.",
      "Omit --expected-version for a compatible unconditional PATCH.",
    ],
    examples: [
      {
        command:
          'oppi agent update Reviewer --instructions "Review risky diffs" --expected-version 3 --json',
      },
      { command: "oppi agent update Reviewer --definition ./agent-update.json --json" },
      { command: "oppi agent update Reviewer --icon-image ./fox.webp --json" },
      {
        command: `oppi agent update Reviewer --tools read,bash --plugins none --mcp none --expected-version 3 --json`,
      },
      {
        command: `oppi agent update Reviewer --definition-json '{"capabilities":{"mcp":{"gmail":["search","read"]}}}' --json`,
      },
    ],
  },
  {
    path: ["agent", "archive"],
    title: "Archive saved Agent",
    summary: "Archive a saved Agent so it is hidden from normal list and launch flows.",
    usage: "oppi agent archive <agent> [--json]",
    arguments: [{ name: "<agent>", summary: "agent id or unique name" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi agent archive Reviewer --json" }],
  },
  {
    path: ["session", "create"],
    title: "Create a session",
    summary: "Launch a workspace session and optionally send its first prompt.",
    usage: "oppi session create --workspace <workspace> --prompt <text> [flags]",
    flags: [
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "workspace id or unique name to launch in",
        required: true,
      },
      {
        name: "--prompt",
        value: "<text>",
        summary: "first prompt sent to the session",
        required: true,
      },
      { name: "--name", aliases: ["-n"], value: "<text>", summary: "session name" },
      {
        name: "--model",
        value: "<model[:thinking]>",
        summary:
          "model override; fuzzy-matched against enabled Pi models; optional :thinking suffix",
      },
      {
        name: "--thinking",
        value: "<level>",
        summary: `thinking level override: ${THINKING_LEVELS.join(", ")}; wins over --model :thinking`,
      },
      {
        name: "--tools",
        aliases: ["-t"],
        value: "<csv>",
        summary: "comma-separated tool allowlist",
      },
      {
        name: "--exclude-tools",
        aliases: ["-xt"],
        value: "<csv>",
        summary: "comma-separated tool denylist",
      },
      {
        name: "--no-tools",
        aliases: ["-nt"],
        summary: "disable all tools",
      },
      {
        name: "--no-builtin-tools",
        aliases: ["-nbt"],
        summary: "disable built-in tools",
      },
      { name: "--worktree", value: "<id>", summary: "workspace worktree id" },
      {
        name: "--agent",
        value: "<agent>",
        summary: "saved Agent id/name; omit or use workspace_default for plain Pi",
      },
      {
        name: "--allow-nested-delegation",
        summary: "authorize this child to spawn sessions; the grant propagates down the subtree",
      },
      {
        name: "--auto-stop",
        summary:
          "stop the session when the turn is done instead of calling session stop; default for a child",
      },
      {
        name: "--no-auto-stop",
        summary: "keep a child loaded until the idle timeout or session stop",
      },
      {
        name: "--engine",
        value: "<classic|durable>",
        summary:
          "agent engine; default durable while Durable Sessions is on (experimental.serverDurable true; off unless set), else classic",
      },
      {
        name: "--idempotency-key",
        value: "<key>",
        summary: "reuse one launch/session across retries of the same request",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Pass @- to --prompt to read the first prompt from stdin.",
      "Without --engine the session starts on the server's default engine: durable while Durable Sessions is on, classic while it is off. --engine classic starts a classic Pi session, which runs Pi extensions; classic gets fixes only. --engine durable is rejected while Durable Sessions is off. On the durable engine with --agent, the saved Agent becomes the session's agent, and a plugin it names that has no durable version is skipped with a warning naming it. An --agent whose launchConstraints.requiredEngine is durable refuses --engine classic.",
      "When a managed session is the caller, create prefixes the prompt with `This is a message from session <caller-id>:` so the child can inspect that source session. Do not type the prefix yourself.",
      "JSON output is compact and returns the launch id as data.session_id.",
      "Managed sessions can create only direct children by default. A root may pass --allow-nested-delegation to authorize a child to spawn its own children; the grant then propagates down the subtree, so explicitly requested grandchild sessions work without re-authorizing at every level.",
      "With --idempotency-key, retrying the same create request reuses the existing launch instead of creating a duplicate session.",
      "If another launcher still owns the active lease for that key, the server can report launch_in_progress; retry with the same key.",
      "If a launcher died with its lease expired and the key's first prompt may or may not have been delivered, the server reports launch_delivery_unknown (409) and does not resend the prompt. Inspect the session, then use a new key if it needs the prompt again.",
      "A child (create called from a managed session) auto-stops by default; pass --no-auto-stop to keep it loaded until the idle timeout. A root session auto-stops only with --auto-stop.",
      "--auto-stop stamps launch.autoStop so callers can skip session stop. The session stops as soon as the agent settles and is ready, with no idle wait. Pending ask/select/confirm/input/editor dialogs keep the session alive until they are answered and the next settle. Work that will wake the session (a running background job, a child's report) keeps it alive too: the turn that work starts settles and stops it. The idle timeout now also applies, so a session nothing wakes still stops. Prompt, steer, and follow-up start a new turn.",
      "With --idempotency-key, retrying the same create request must resolve to the same auto-stop value or the server reports a conflict.",
      "--model accepts exact provider/model IDs or fuzzy text like sonnet; it resolves against /models, which is filtered by Pi enabledModels.",
      "--model also accepts an optional :thinking suffix such as sonnet:high. --thinking wins if both are present.",
      "Without --agent, --tools, --exclude-tools, --no-tools, and --no-builtin-tools write the session's own tool policy. With --agent they are refused: a saved Agent states its own capabilities.",
      "CLI session targets accept a unique Session.id prefix, for example 11111111. JSON, HTTP, and oppi://session/ links still use the full UUID, for example 11111111-1111-4111-8111-111111111111.",
    ],
    examples: [
      {
        command:
          'oppi session create --workspace ws_123 --prompt "Inspect the failing CLI test" --idempotency-key cli-test-001',
      },
      {
        command:
          'oppi session create --agent Reviewer --workspace ws_123 --prompt "Review this" --json',
      },
    ],
  },
  {
    path: ["session", "import"],
    title: "Import a terminal Pi session",
    summary:
      "Turn a Pi session started in a terminal into an Oppi session, like tapping it in the app.",
    usage: "oppi session import <path-or-local-id> [--workspace <workspace>] [flags]",
    arguments: [
      {
        name: "<path-or-local-id>",
        summary:
          "Pi session JSONL path, or its Pi session id; a relative path resolves from the current directory",
      },
    ],
    flags: [
      {
        name: "--workspace",
        value: "<workspace>",
        summary: "workspace id or unique name; inferred from the current directory when omitted",
      },
      { name: "--worktree", value: "<id>", summary: "workspace worktree id" },
      { name: "--name", aliases: ["-n"], value: "<text>", summary: "session name" },
      {
        name: "--model",
        value: "<model>",
        summary:
          "model override; fuzzy-matched against enabled Pi models. A durable import's new turns use it, else the branch's last model while its provider is signed in, else the server's default model",
      },
      {
        name: "--engine",
        value: "<classic|durable>",
        summary:
          "classic keeps the file as a session the terminal can continue; durable copies its history into a new durable session. Default: classic, or durable on a durable-only server",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "The file must be a Pi session JSONL under the server's Pi sessions root (~/.pi/agent/sessions/) whose working directory is the workspace folder or inside it.",
      "A durable import copies the messages of the file's current branch (tool calls and results, images, compactions) as finished history: no model call runs, and the file is never changed. Answers keep the model that wrote them. A durable-only server imports this way. Files over 64 MB are refused.",
      "Importing a file that is already imported returns its existing session instead of adding another; use this to find a terminal session again.",
      "JSON output is compact and returns the session id as data.session_id.",
      "A Pi session id comes from `oppi session list --workspace <workspace> --json` as pi_session_id. Once imported, the same id resolves to the existing session.",
    ],
    examples: [
      {
        command:
          "oppi session import ~/.pi/agent/sessions/oppi/2026-08-01T09-00-00-000Z_abc.jsonl --workspace Oppi",
      },
      {
        command:
          'oppi session import 11111111-1111-4111-8111-111111111111 --workspace ws_123 --name "Recovered session" --json',
      },
    ],
  },
  {
    path: ["extensions"],
    title: "Extensions and plugins",
    summary:
      "List, enable, and disable the server's classic Pi extensions and plugins, remove and restore built-in plugins, and reload plugins.",
    usage: "oppi extensions <list|enable|disable|remove|restore|reload> [name|id] [--json]",
    description: [
      "Durable sessions load extensions from plugins: Oppi's built-in plugins, then the owner's in ~/.pi/agent/plugins/ and in enabled user-scope Pi packages. A plugin is a folder with a package.json name and a server.ts whose facet contributes one extension through oppi/v1; a package lists several in package.json chord.plugins, and <name>.server.ts in the plugin folder is a plugin too. The server loads them when its durable store opens and again on reload (or /reload in a durable session), without a restart.",
    ],
    subcommands: [
      { name: "list", summary: "show every extension and plugin and whether it is on" },
      { name: "enable", summary: "turn an extension or plugin on again" },
      { name: "disable", summary: "turn an extension or plugin off" },
      { name: "remove", summary: "stop loading a built-in plugin at all" },
      { name: "restore", summary: "load a removed built-in plugin again" },
      { name: "reload", summary: "discover and load every plugin again, replacing installed code" },
    ],
    notes: [
      "Works on every server, with or without experimental.serverDurable; extensions load when the server opens its durable store.",
      "A session without a saved Agent is plain Pi: Pi's tools, AGENTS.md and Skills, the core built-ins (oppi-file-tools, oppi-project-context), and the plugins that are on. ask, background-jobs, subagents, oppi-sql-explorer, and the example-* plugins ship off; a saved Agent gets the ones it names.",
      "A plugin of yours whose extension or a tool has the name of a built-in's replaces that built-in: the list shows the built-in as replaced, and sessions select yours.",
    ],
    examples: [{ command: "oppi extensions list" }, { command: "oppi extensions reload" }],
  },
  {
    path: ["extensions", "list"],
    title: "List extensions and plugins",
    summary: "Show the server's extension list, as the app's Extensions page reads it.",
    usage: "oppi extensions list [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "One row per classic Pi extension and per plugin; a Pi package with both is one row under its classic ID. Oppi's built-ins are listed, the core ones marked required.",
      "JSON data: extensions, the rows of GET /server/resources/extensions?plugins=true (without the flag, rows that are only a plugin are left out): id, name, state (on, off, error), loadError, warnings (a removed or replaced built-in says so here), kinds (plugin, pi-extension), source (built-in, owner), and for a plugin, plugin: extension, required, enabled, runtimes, tools, hooks, sections, wraps, tasks, loadError, kept. pluginsUnavailable, when present, says why no plugin could be listed.",
    ],
    examples: [{ command: "oppi extensions list --json" }],
  },
  {
    path: ["extensions", "enable"],
    title: "Enable an extension or plugin",
    summary: "Turn a row of the extension list on again.",
    usage: "oppi extensions enable <name|id> [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "Names a row by its ID, its name, or its plugin's extension name; a name two rows share needs the ID.",
      "A classic extension (a Pi package with a plugin included) is turned on in Pi's settings, and its plugin reloads. Your own plugins are tracked in experimental.durableExtensions.ownerOff (unloaded when off, reloaded when turned back on). Built-in plugins that ship off (ask, background-jobs, subagents, oppi-sql-explorer, the example-* plugins) use experimental.durableExtensions.enabled; other built-ins use experimental.durableExtensions.disabled. New sessions follow at once, an open session at its next attach (open, resume, or server restart) or /reload. No restart needed.",
    ],
    examples: [
      { command: "oppi extensions enable sql-explorer" },
      { command: "oppi extensions enable example-bookmarks" },
    ],
  },
  {
    path: ["extensions", "disable"],
    title: "Disable an extension or plugin",
    summary: "Turn a row of the extension list off.",
    usage: "oppi extensions disable <name|id> [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "Names a row as enable does. A classic extension (a Pi package with a plugin included) is turned off in Pi's settings, and its plugin is uninstalled by the reload that follows.",
      "Turning one of your own plugins off writes experimental.durableExtensions.ownerOff and reloads so its code is unloaded and not imported again until enabled. A built-in plugin stays installed so its pending work can finish; sessions stop selecting it (writes experimental.durableExtensions.disabled, or removes a default-off built-in from enabled). A saved Agent that lists a held-back plugin refuses to start until that plugin is enabled again. No restart needed.",
      "A core built-in (plugin.required in the list) cannot be disabled.",
    ],
    examples: [{ command: "oppi extensions disable sql-explorer" }],
  },
  {
    path: ["extensions", "remove"],
    title: "Remove a built-in plugin",
    summary: "Stop loading one of Oppi's built-in plugins.",
    usage: "oppi extensions remove <name|id> [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "Names a row as enable does. Writes the built-in plugin's name to experimental.durableExtensions.removed in the server config and reloads the plugins: its tools, prompt sections, and tasks leave every session, and a saved Agent that names it refuses to start until restored. Live Voice calls work without oppi-live-voice but have no speak tool.",
      "The core built-ins (plugin.required in the list) and your own plugins cannot be removed; uninstall your own package instead.",
    ],
    examples: [{ command: "oppi extensions remove oppi-sql-explorer" }],
  },
  {
    path: ["extensions", "restore"],
    title: "Restore a removed built-in plugin",
    summary: "Load a built-in plugin you removed again.",
    usage: "oppi extensions restore <name|id> [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "Takes the plugin's name off experimental.durableExtensions.removed and reloads the plugins. Whether sessions select it is then its on/off switch, as before it was removed.",
    ],
    examples: [{ command: "oppi extensions restore oppi-sql-explorer" }],
  },
  {
    path: ["extensions", "reload"],
    title: "Reload durable extensions",
    summary: "Discover and load every plugin again in the running server.",
    usage: "oppi extensions reload [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "A reloaded extension replaces the installed one with the same name: running tool calls finish on the old code, and the next request or call uses the new code.",
      "A plugin that fails to load keeps its previous code installed and is listed under errors and kept. A plugin that is gone is uninstalled. A plugin of yours with a built-in's extension or tool name replaces that built-in (never the core); otherwise a new plugin that takes a name, tool, or task another plugin has is an error, and plugins already loaded keep theirs.",
      "Sessions pick up a newly added extension the next time they attach (open, resume, or server restart).",
      "JSON data: loaded, kept, removed, skipped, errors. loaded and kept items have name (the plugin's, as the list shows it), entry, runtimes, tools, builtIn (one of Oppi's built-in plugins), required; skipped and errors items have entry, message, and plugin when the issue is one plugin's.",
    ],
    examples: [{ command: "oppi extensions reload --json" }],
  },
  {
    path: ["mcp"],
    title: "MCP servers",
    summary:
      "List one mcp.json's MCP servers and change a server's settings, as the app's MCP Servers screen does.",
    usage: "oppi mcp <list|set|phone> [server] [--workspace <id>] [--json]",
    subcommands: [
      { name: "list", summary: "show the servers and their settings" },
      { name: "set", summary: "change one server's settings" },
      { name: "phone", summary: "serve your iPhone's phone tools to an MCP client over stdio" },
    ],
    notes: [
      "Without --workspace: the global ~/.pi/agent/mcp.json. With it: that host workspace's .pi/mcp.json. Add, remove, and sign in with pi mcp on the host, or from MCP Servers in the app.",
    ],
    examples: [{ command: "oppi mcp list" }, { command: "oppi mcp set gmail --elicitation form" }],
  },
  {
    path: ["mcp", "phone"],
    title: "Phone tools for a local MCP client",
    summary:
      "Serve your iPhone's phone tools as an MCP server over stdio, for an MCP client on this Mac.",
    usage: "oppi mcp phone [--client <label>]",
    flags: [
      {
        name: "--client",
        value: "<label>",
        summary: "the name the iPhone's approval sheet shows for the client (or OPPI_MCP_CLIENT)",
      },
      { name: "--json", summary: "accepted and ignored: stdout is MCP JSON-RPC already" },
    ],
    notes: [
      "Needs experimental.localPhoneMcp on the server ('oppi config set experimental.localPhoneMcp true', then restart); while it is off, the first request fails and the command exits 1 with the reason on stderr.",
      "Each request goes to the running server over the owner's local socket, never the network. The iPhone asks about every call as a local MCP client on this machine, with the label you gave, and Always Allow there covers only local MCP clients.",
      'In an MCP client\'s mcp.json: {"mcpServers":{"oppi-phone":{"command":"oppi","args":["mcp","phone","--client","Pi Roam"]}}}',
    ],
    examples: [{ command: "oppi mcp phone --client 'Pi Roam'" }],
  },
  {
    path: ["mcp", "list"],
    title: "List MCP servers",
    summary: "Show one scope's MCP servers with their last known status.",
    usage: "oppi mcp list [--workspace <id>] [--json]",
    flags: [
      { name: "--workspace", value: "<id>", summary: "a host workspace's own servers" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "JSON data: scope, as GET /mcp/scopes/<scope>/servers?cached=true answers: id, title, kind, errors, and servers (name, transport, enabled, exposure, elicitation, state, tools, error).",
    ],
    examples: [{ command: "oppi mcp list --json" }],
  },
  {
    path: ["mcp", "set"],
    title: "Change an MCP server's settings",
    summary:
      "Choose whether a server may ask you questions, and whether it may send you to a page.",
    usage:
      "oppi mcp set <server> --elicitation <off|form|form-and-links> [--workspace <id>] [--json]",
    flags: [
      {
        name: "--elicitation",
        value: "<off|form|form-and-links>",
        summary: "never asks, asks on a card, or also opens a link you consent to",
        required: true,
      },
      { name: "--workspace", value: "<id>", summary: "a host workspace's own server" },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      'Writes "oppi": {"elicitation": "<value>"} in the server\'s mcp.json entry, or removes it for off. In durable sessions a server with it on may ask you for input while one of its tools runs: an Ask card, which waits up to the server\'s timeout (60 seconds unless its entry sets timeout). form-and-links also lets it ask you to open a page, shown with its host and opened in your browser only when you tap Open in Browser. New sessions pick the change up.',
    ],
    examples: [{ command: "oppi mcp set gmail --elicitation form" }],
  },
  {
    path: ["vault"],
    title: "Credential vault",
    summary:
      "Show the login vault's mode and coverage, or print the root-owned admin commands to manage it.",
    usage: "oppi vault <status|enable|disable|route> [flags]",
    subcommands: [
      {
        name: "status",
        summary: "show the mode, per-provider coverage, approved and waiting routes",
      },
      {
        name: "enable",
        summary: "print the signed macOS installer command to turn vault mode on",
      },
      {
        name: "disable",
        summary: "print the root-owned oppi-vault-admin command to disable the vault",
      },
      {
        name: "route list",
        summary: "list approved admin routes (use root-owned oppi-vault-admin for add/remove)",
      },
    ],
    notes: [
      "Standard mode (auth.json, no sudo) is the default. Once the vault marker is installed, an unavailable broker fails closed with 'Credential vault unavailable'.",
      `Never run owner-writable oppi under sudo. Privileged mutations run only through ${VAULT_ADMIN} or /usr/bin/sudo /usr/sbin/installer.`,
    ],
    examples: [
      { command: "oppi vault status" },
      {
        command: `${VAULT_ADMIN} route add --provider anthropic --origin https://gateway.example.com --path /v1/messages --methods POST --credential-header x-api-key --reason 'local gateway'`,
      },
    ],
  },
  {
    path: ["vault", "status"],
    title: "Vault status",
    summary:
      "Show the mode, per-provider coverage, approved routes and requests waiting for approval.",
    usage: "oppi vault status [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "Fetches GET /vault/status from the running server; no secret is included.",
      "Coverage states: protected, not_protected, managed_elsewhere, waiting_for_approval.",
    ],
    examples: [{ command: "oppi vault status" }, { command: "oppi vault status --json" }],
  },
  {
    path: ["vault", "enable"],
    title: "Enable vault",
    summary: "Print the signed macOS installer command to install the vault package.",
    usage: "oppi vault enable [--package <path>] [--json]",
    flags: [
      {
        name: "--package",
        value: "<path>",
        summary: "the Developer ID-signed installer package path to include in the printed command",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      `Never run owner-writable oppi under sudo. The printed command copies the package into a root-owned folder, accepts it only when /usr/sbin/pkgutil shows an Apple distribution signature from a Developer ID Installer certificate of team ${VAULT_PACKAGE_TEAM_ID}, then runs /usr/sbin/installer on that copy.`,
      "The next server start runs the auth.json migration under Pi's lock and fails closed if the broker is unavailable.",
    ],
    examples: [
      {
        command: vaultInstallCommand("/path/to/OppiVault.pkg"),
      },
    ],
  },
  {
    path: ["vault", "disable"],
    title: "Disable vault",
    summary: "Explicit root-only opt-out via the root-owned oppi-vault-admin binary.",
    usage: `${VAULT_ADMIN} disable [--restore-credentials] [--json]`,
    flags: [
      {
        name: "--restore-credentials",
        summary: "write stored credentials back to auth.json under Pi's lock first",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      "Without --restore-credentials keys are not exported; you sign in again. No owner-writable file can turn the vault off or restore keys.",
      "Owner-writable oppi refuses to perform disable directly and prints the root-owned oppi-vault-admin command.",
    ],
    examples: [
      { command: `${VAULT_ADMIN} disable` },
      {
        command: `${VAULT_ADMIN} disable --restore-credentials`,
      },
    ],
  },
  {
    path: ["vault", "route"],
    title: "Vault routes",
    summary: "List routes with oppi, or add/remove them with root-owned oppi-vault-admin.",
    usage: `${VAULT_ADMIN} route <add|remove|list> [flags]`,
    subcommands: [
      { name: "add", summary: "approve a provider origin, path prefix and methods with a reason" },
      { name: "remove", summary: "remove matching approved routes (safe direction)" },
      { name: "list", summary: "list approved admin routes" },
    ],
    flags: [
      { name: "--provider", value: "<id>", summary: "model provider id the credential belongs to" },
      {
        name: "--origin",
        value: "<https://host>",
        summary: "https origin (host name, no IP or wildcard)",
      },
      { name: "--path", value: "</prefix>", summary: "path prefix to allow" },
      { name: "--methods", value: "<GET,POST>", summary: "comma-separated HTTP methods" },
      {
        name: "--credential-header",
        value: "<header>",
        summary:
          "the one header the route takes its credential in: authorization, x-api-key, x-goog-api-key, api-key or cf-aig-authorization (required; the approval command names the refused request's)",
      },
      { name: "--reason", value: "<text>", summary: "why this route is needed (shown in the app)" },
      {
        name: "--allow-private",
        summary: "explicitly allow an origin that resolves to a private/loopback address",
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    notes: [
      `Add and remove run only through ${VAULT_ADMIN} and write the root-owned routes file; an owner-writable file is ignored by the broker.`,
      "Sign-in/token paths can never be approved.",
    ],
    examples: [
      { command: "oppi vault route list" },
      {
        command: `${VAULT_ADMIN} route add --provider anthropic --origin https://gateway.example.com --path /v1/messages --methods POST --credential-header x-api-key --reason 'MCP server docs'`,
      },
      {
        command: `${VAULT_ADMIN} route remove --provider anthropic --origin https://gateway.example.com`,
      },
    ],
  },
];

export function listCliHelpTopicPaths(): readonly string[][] {
  return HELP_TOPICS.map((topic) => [...topic.path]);
}

export function resolveHelpTopic(path: CliHelpPath): HelpTopic | undefined {
  const normalized = [...path].map((part) => part.toLowerCase()).filter(Boolean);
  return HELP_TOPICS.find((topic) => samePath(topic.path, normalized));
}

export function helpTopicToJson(topic: HelpTopic): HelpJsonTopic {
  return JSON.parse(JSON.stringify(topic)) as HelpJsonTopic;
}

function helpTokenIndex(positional: readonly string[]): number {
  return positional.findIndex((part) => part.trim().toLowerCase() === "help");
}

export function isNestedHelpRequest(
  command: string,
  positional: readonly string[],
  flags: Record<string, string>,
): boolean {
  const normalizedCommand = command.trim().toLowerCase();
  if (
    normalizedCommand === "help" ||
    normalizedCommand === "--help" ||
    normalizedCommand === "-h"
  ) {
    return true;
  }
  // Treat a bare `help` token at any positional depth as discovery. This check must run
  // before dispatch so ignored arguments can never turn a help request into a mutation.
  return isHelpFlag(flags) || helpTokenIndex(positional) !== -1;
}

export function helpPathFor(command: string, positional: readonly string[]): string[] {
  const normalizedCommand = command.trim().toLowerCase();
  let path: string[];
  if (
    normalizedCommand === "help" ||
    normalizedCommand === "--help" ||
    normalizedCommand === "-h"
  ) {
    path = positional.filter((part) => part.trim().toLowerCase() !== "help");
  } else {
    const tokenIndex = helpTokenIndex(positional);
    if (tokenIndex === 0) {
      // Support both `noun help verb` and `noun verb help` spellings.
      path = [
        command,
        ...positional.slice(1).filter((part) => part.trim().toLowerCase() !== "help"),
      ];
    } else if (tokenIndex > 0) {
      path = [command, ...positional.slice(0, tokenIndex)];
    } else {
      path = [command, ...positional.filter((part) => part.trim().toLowerCase() !== "help")];
    }
  }

  if (path[0] && path[1]) path[1] = canonicalSubcommand(path[0], path[1]);

  // Ignore trailing positionals once help has been requested, but keep the longest
  // known topic so `noun verb ignored help` cannot fall into a mutating handler.
  const originalPath = [...path];
  const rootTopic = path[0] ? resolveHelpTopic([path[0]]) : undefined;
  while (path.length > 1 && !resolveHelpTopic(path)) path.pop();
  const resolved = resolveHelpTopic(path);
  if (resolved && (path.length >= 2 || !rootTopic?.subcommands?.length)) return path;
  return originalPath;
}

/** Verb spellings a noun accepts for another verb's topic. */
const SUBCOMMAND_ALIASES: Readonly<Record<string, Readonly<Record<string, string>>>> = {
  session: { start: "create" },
  workspace: { remove: "delete" },
};

/** The verb a noun runs when none is given: `oppi session` lists sessions. */
const DEFAULT_SUBCOMMANDS: Readonly<Record<string, string>> = {
  agent: "list",
  config: "show",
  datasource: "list",
  devices: "list",
  pin: "list",
  schedule: "list",
  server: "status",
  session: "list",
  wait: "session",
  workspace: "list",
  worktree: "list",
};

/**
 * Flags every command accepts besides its topic's own. Help flags never reach dispatch; `--json`
 * is not global, because most setup commands do not write an envelope.
 */
const GLOBAL_FLAGS: readonly string[] = ["help"];

function canonicalSubcommand(noun: string, subcommand: string): string {
  return SUBCOMMAND_ALIASES[noun]?.[subcommand] ?? subcommand;
}

/**
 * The topic whose flags an invocation may use: the verb's topic, or the noun's when the noun has
 * no verbs. An unknown or missing verb of a noun that has verbs gets no topic: dispatch reports
 * the verb, which is the real mistake.
 */
function invocationTopic(command: string, positional: readonly string[]): HelpTopic | undefined {
  const noun = command === "--version" || command === "-v" ? "version" : command;
  const nounTopic = resolveHelpTopic([noun]);
  if (!nounTopic?.subcommands?.length) return nounTopic;
  const verb = positional[0] ?? DEFAULT_SUBCOMMANDS[noun];
  return verb === undefined ? undefined : resolveHelpTopic([noun, canonicalSubcommand(noun, verb)]);
}

type FlagRejection = { message: string; jsonAccepted: boolean; exitCode: number };

/**
 * The exit code for arguments the parser refused (`CliUsageError`), from their command's topic;
 * the words that are not flags stand in for the positionals the parse never produced.
 */
export function usageExitCodeForArgs(args: readonly string[]): number {
  const [command = "help", ...rest] = args;
  const words = rest.filter((arg) => !arg.startsWith("-"));
  return invocationTopic(command, words)?.usageExitCode ?? 1;
}

function flagRejection(parsed: ParsedCliArgs): FlagRejection | undefined {
  const topic = invocationTopic(parsed.command, parsed.positional);
  if (!topic) return undefined;
  const declared = topic.flags ?? [];
  const accepted = new Set(GLOBAL_FLAGS);
  for (const flag of declared) {
    for (const spelling of [flag.name, ...(flag.aliases ?? [])]) {
      // Shorts (`-n`) reach the flags map under their long name.
      if (spelling.startsWith("--")) accepted.add(spelling.slice(2));
    }
  }
  const unsupported = Object.keys(parsed.flags)
    .filter((flag) => !accepted.has(flag))
    .map((flag) => parsed.shortSpellings[flag] ?? `--${flag}`)
    .sort();
  if (unsupported.length === 0) return undefined;

  const label = topic.path.join(" ");
  const names = declared.map((flag) => flag.name);
  // The parser does not split `--flag=value`; name the spelling it does read.
  const equalsForm = unsupported
    .map((flag) => flag.split("=")[0] ?? "")
    .find((flag, index) => unsupported[index] !== flag && accepted.has(flag.slice(2)));
  const equalsHint = equalsForm
    ? ` Use ${equalsForm} <value>; the equals form is not supported.`
    : "";
  return {
    message: `Unsupported flag for '${label}': ${unsupported.join(", ")}. Accepted flags: ${names.join(", ") || "none"}.${equalsHint} Run 'oppi ${label} --help'.`,
    jsonAccepted: accepted.has("json"),
    exitCode: topic.usageExitCode ?? 1,
  };
}

/**
 * The help topics are the flag allow-list of every command: a flag its topic does not declare
 * (by name or alias) is refused before dispatch, so a guessed flag fails instead of doing nothing.
 */
export function unsupportedFlagsMessage(parsed: ParsedCliArgs): string | undefined {
  return flagRejection(parsed)?.message;
}

/** Reports an unsupported flag as the command's failure; true when the command must not run. */
export function rejectUnsupportedFlags(parsed: ParsedCliArgs): boolean {
  const rejection = flagRejection(parsed);
  if (rejection === undefined) return false;
  const { message } = rejection;
  const line = c.red(`  Error: ${message}`);
  // An envelope only where the command writes one; a refused --json gets the plain error.
  if (rejection.jsonAccepted && parsed.flags.json === "true") {
    writeJsonEnvelope({ ok: false, error: { message } });
    captureHumanCliOutput(() => writeHumanLine(line));
  } else {
    writeHumanLine(line);
  }
  setCapturedCliExitCode(rejection.exitCode);
  return true;
}

export function writeCliHelpOutput(topic: HelpTopic, jsonOutput: boolean): void {
  if (jsonOutput) {
    writeJsonEnvelope({ ok: true, data: { help: helpTopicToJson(topic) } });
    captureHumanCliOutput(() => writeHumanLine(renderHelpTopic(topic)));
    return;
  }
  writeHumanLine(renderHelpTopic(topic));
}

export function renderHelpTopic(topic: HelpTopic): string {
  const lines: string[] = [];

  lines.push(`  ${c.bold(topic.title)}`);
  lines.push("");
  lines.push(`  ${topic.summary}`);
  lines.push("");

  if (topic.usage) {
    lines.push(`  ${c.bold("Usage:")} ${topic.usage}`);
    lines.push("");
  }

  appendParagraphs(lines, topic.description);
  appendExamples(lines, "Common flows", topic.commonFlows);
  appendItems(lines, "Subcommands", topic.subcommands);
  appendItems(lines, "Arguments", topic.arguments);
  appendItems(lines, "Common keys", topic.keys);
  appendFlags(lines, topic.flags);
  appendParagraphs(lines, topic.notes, "Notes");
  appendExamples(lines, "Examples", topic.examples);

  return lines.join("\n");
}

function samePath(a: readonly string[], b: readonly string[]): boolean {
  return a.length === b.length && a.every((part, index) => part === b[index]);
}

function appendParagraphs(
  lines: string[],
  paragraphs: string[] | undefined,
  heading?: string,
): void {
  if (!paragraphs || paragraphs.length === 0) return;
  if (heading) {
    lines.push(`  ${c.bold(`${heading}:`)}`);
    lines.push("");
  }
  for (const paragraph of paragraphs) {
    lines.push(`  ${paragraph}`);
  }
  lines.push("");
}

function appendItems(lines: string[], heading: string, items: HelpItem[] | undefined): void {
  if (!items || items.length === 0) return;
  lines.push(`  ${c.bold(`${heading}:`)}`);
  lines.push("");
  const width = Math.max(...items.map((item) => item.name.length));
  for (const item of items) {
    lines.push(`    ${c.cyan(item.name.padEnd(width))}  ${item.summary}`);
  }
  lines.push("");
}

function appendFlags(lines: string[], flags: HelpFlag[] | undefined): void {
  if (!flags || flags.length === 0) return;
  lines.push(`  ${c.bold("Flags:")}`);
  lines.push("");
  const labels = flags.map(
    (flag) =>
      `${[flag.name, ...(flag.aliases ?? [])].join(", ")}${flag.value ? ` ${flag.value}` : ""}`,
  );
  const width = Math.max(...labels.map((label) => label.length));
  flags.forEach((flag, index) => {
    const label = labels[index] ?? flag.name;
    const required = flag.required ? c.yellow(" required") : "";
    lines.push(`    ${c.cyan(label.padEnd(width))}  ${flag.summary}${required}`);
  });
  lines.push("");
}

function appendExamples(
  lines: string[],
  heading: string,
  examples: HelpExample[] | undefined,
): void {
  if (!examples || examples.length === 0) return;
  lines.push(`  ${c.bold(`${heading}:`)}`);
  lines.push("");
  for (const example of examples) {
    lines.push(`    ${c.dim(example.command)}`);
    if (example.summary) lines.push(`      ${c.dim(example.summary)}`);
  }
  lines.push("");
}
