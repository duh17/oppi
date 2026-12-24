import { existsSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";

import ts from "typescript";

export const SERVER_ARCHITECTURE_GUIDE =
  "dev/architecture-server.md#server-boundary-rules-current-code";
export const IOS_ARCHITECTURE_GUIDE =
  "dev/architecture-client.md#client-boundary-rules-current-code";

const SERVER_COMPOSITION_ROOT = "server/src/server.ts";
const SERVER_ENTRY_FILE = "server/src/cli.ts";
const SERVER_TYPES_CONTRACT_FILE = "server/src/types.ts";
const SERVER_TYPES_CONTRACT_BARREL_PREFIX = "./types/";
const SERVER_TYPES_CONTRACT_SHARED_BARREL = "./shared/types.js";

// `server/src/shared/` is the package `oppi-shared`: what the server and its Pi Roam plugins both
// use. It imports only itself, `node:*`, and the packages its package.json lists, types included,
// so it can be used without the server; the plugins take nothing else from the server's source.
const SERVER_SHARED_ROOT = "server/src/shared/";
const ROAM_PLUGIN_ROOTS = ["pi-extensions/oppi-roam/", "pi-extensions/oppi-usage/"];
const ROAM_PLUGIN_BUNDLES = new Set(ROAM_PLUGIN_ROOTS.map((root) => `${root}core/oppi.js`)); // generated from core/entry.ts
const SERVER_SESSION_FACADE_FILE = "server/src/sessions.ts";
const SERVER_MIRROR_SESSION_RESUME_FILE = "server/src/mirror-session-resume.ts";
const SERVER_CLI_APP_STATE_API_FIRST_FILES = new Set([
  "server/src/cli/local-api-client.ts",
  "server/src/cli/resources.ts",
]);
const SERVER_CLI_APP_STATE_API_FIRST_PREFIXES = ["server/src/cli/commands/"];
const SERVER_CLI_APP_STATE_DB_IMPORT_TARGETS = new Set([
  "server/src/storage.ts",
  "server/src/sqlite-compat.ts",
]);

const SERVER_ROUTE_TO_ROUTE_ALLOWED_IMPORTERS = new Set(["server/src/routes/index.ts"]);
const SERVER_ROUTE_TO_ROUTE_ALLOWED_TARGETS = new Set([
  "server/src/routes/http.ts",
  "server/src/routes/session-files.ts",
  "server/src/routes/session-list-handlers.ts",
  "server/src/routes/session-trace-handlers.ts",
  "server/src/routes/theme-convert.ts",
  "server/src/routes/types.ts",
]);

const SERVER_MIRROR_RESUME_IMPORT_ALLOWED_FILES = new Set([
  "server/src/session-lifecycle-service.ts",
]);

// ConfigStore.updateConfig writes any Partial<ServerConfig>. Settings reach config.json through
// the settings registry (server/src/settings/**); persistence modules own the rest.
// The match is textual: a `.updateConfig(` call on any receiver, comments ignored. It does not
// follow an alias (`const save = store.updateConfig`) or a computed name (`store["updateConfig"]`),
// and it does not cover `mutate`/`mutateConfig`, the locked read-merge-write other code uses.
const SERVER_CONFIG_UPDATE_ALLOWED_PREFIXES = ["server/src/storage/", "server/src/settings/"];
const SERVER_CONFIG_UPDATE_CALL = /\.\s*updateConfig\s*\(/g;

// Pi code its package root does not export is read through `pi-private.ts`, which names the
// missing export when Pi moves it; it alone locates Pi's package (`PI_PACKAGE_ENTRY`).
const SERVER_PI_PRIVATE_FILE = "server/src/pi-private.ts";
const SERVER_PI_PACKAGE_LOCATE =
  /import\.meta\.resolve\(\s*["']@earendil-works\/pi-coding-agent["']/;

// Plugin code the plugin host loads imports upstream Pi packages only through `oppi/v1`, so the
// next pi-durable or Chord bump lands in `oppi-v1.ts`. Exempt: classic Pi extensions (and code
// only they share), which Pi itself loads, and files the server imports natively; `oppi/v1`
// resolves only inside the plugin host.
const SERVER_PLUGIN_UPSTREAM_IMPORT = /^@earendil-works\//;
const SERVER_PLUGIN_UPSTREAM_IMPORT_ALLOWED_FILES = new Set([
  // Classic Pi extensions, also published as Pi packages.
  "server/plugins/ask/extensions/ask.ts",
  "server/plugins/ask/extensions/ask-terminal.ts",
  "server/plugins/auto-name/index.ts",
  "server/plugins/auto-name/core.ts",
  "server/plugins/background-jobs/index.ts",
  "server/plugins/background-jobs/index.test.ts",
  "server/plugins/subagents/index.ts",
  "server/plugins/classic-params.ts",
  // Imported natively by server/src.
  "server/plugins/background-jobs/contract.ts",
  "server/plugins/project-context/contract.ts",
  "server/plugins/subagents/contract.ts",
  "server/plugins/working-words/contract.ts",
]);

// A plugin's facet (`server/plugins/<name>/server.ts`) reaches the server only through `oppi/v1`:
// besides it and `oppi/v1/schema`, Node's own modules, files in its own folder, and another
// plugin's `contract.ts` (what the server and other plugins share with that plugin). Server
// internals by path (`../../src/…`) and any package are refused, so `oppi/v1` stays the whole
// surface a plugin is written against. The files a facet imports are not held to this yet.
const SERVER_PLUGIN_FACET = /^server\/plugins\/([^/]+)\/server\.ts$/;
const SERVER_PLUGIN_FACET_MODULES = new Set(["oppi/v1", "oppi/v1/schema"]);

/** The one shared module a built-in plugin imports: `subagents` writes the entries it defines. */
function isSubagentsAgentMessageImport(importer, specifier) {
  return (
    importer.startsWith("server/plugins/subagents/") &&
    path.posix.join(path.posix.dirname(importer), specifier) ===
      `${SERVER_SHARED_ROOT}agent-message.js`
  );
}

function isAllowedPluginFacetImport(importer, specifier) {
  if (SERVER_PLUGIN_FACET_MODULES.has(specifier) || specifier.startsWith("node:")) return true;
  if (!specifier.startsWith(".")) return false;
  if (isSubagentsAgentMessageImport(importer, specifier)) return true;
  const pluginDir = path.posix.dirname(importer);
  const target = path.posix.normalize(path.posix.join(pluginDir, specifier));
  if (target.startsWith(`${pluginDir}/`)) return true;
  return /^server\/plugins\/[^/]+\/contract\.(?:js|ts)$/.test(target);
}

/** A relative import from plugin code into the server's own source, types included. */
function reachesServerSource(importer, specifier) {
  if (!specifier.startsWith(".") || isSubagentsAgentMessageImport(importer, specifier)) return false;
  const target = path.posix.normalize(path.posix.join(path.posix.dirname(importer), specifier));
  return target.startsWith("server/src/");
}

// `session-lifecycle-state.ts` is the only writer of `Session.status`. The match is textual: any
// `.status`/`["status"]` assignment, comments ignored, so files that own a different `status`
// field are listed by name. New rows set their status in an object literal, which this allows.
const SERVER_SESSION_STATUS_ASSIGNMENT =
  /(?:\.\s*status|\[\s*["'`]status["'`]\s*\])\s*(?:\?\?|\|\||&&)?=(?![=>])/g;
const SERVER_SESSION_STATUS_WRITER_ALLOWED_FILES = new Set([
  "server/src/session-lifecycle-state.ts",
  // Seeds sessions in a chosen state for UI tests.
  "server/src/routes/e2e-ui-harness.ts",
  // Not a Session: the update installer, a speech provider, a provider sign-in flow.
  "server/src/server-update.ts",
  "server/src/stt-provider.ts",
  "server/src/provider-auth/flow-store.ts",
  // SQL over stored rows.
  "server/src/storage/session-sqlite-store.ts",
]);
// Not a Session: CLI errors and the CLI's own watch state.
const SERVER_SESSION_STATUS_WRITER_ALLOWED_PREFIXES = ["server/src/cli/"];

const SERVER_PI_TUI_RUNTIME_CHECK_ALLOWED_FILES = new Set([
  "server/src/session-lifecycle-service.ts",
  "server/src/runtime-router.ts",
  "server/src/pi-tui-mirror-runtime.ts",
  "server/src/pi-tui-session-classification.ts",
  "server/src/mirror-session-resume.ts",
  "server/src/session-runtime-capabilities.ts",
]);

const APPLE_SHARED_CORE_ROOT = "clients/apple/OppiCore/";
// Debug harnesses and screenshot previews: compiled into the iOS app target in Debug only,
// held to the same iOS rules as the app source they render.
const IOS_DEBUG_HARNESS_ROOT = "clients/apple/OppiDebugHarness/";
const IOS_APP_SOURCE_ROOTS = ["clients/apple/Oppi/", IOS_DEBUG_HARNESS_ROOT];
const APPLE_SHARED_CORE_PLATFORM_ADAPTER_PREFIXES = [`${APPLE_SHARED_CORE_ROOT}PlatformAdapters/`];
const APPLE_SHARED_CORE_FORBIDDEN_IMPORTS = new Set([
  "UIKit",
  "AppKit",
  "SwiftUI",
  "ActivityKit",
  "UserNotifications",
  "Speech",
  "AVFoundation",
  "WebKit",
  "MetricKit",
]);

const IOS_RUNTIME_UI_FREE_FILES = [
  "clients/apple/OppiCore/Runtime/TimelineReducer.swift",
  "clients/apple/OppiCore/Runtime/DeltaCoalescer.swift",
];

// Feature UI starts and ends dictation only through ComposerShared, which keeps keyboard
// restore, rollback, and ownership identity in one place.
const IOS_TEST_TARGET_ROOTS = [
  "clients/apple/OppiTests/",
  "clients/apple/OppiUITests/",
  "clients/apple/OppiE2ETests/",
  "clients/apple/OppiPerfTests/",
];
const IOS_TEST_FILE_LITERAL = /#file(?:Path)?\b/g;

/**
 * The first #file/#filePath in a test source that is not a failure-location default argument
 * (`file: StaticString = #filePath,` or `file: String = #file)`), or null.
 */
function findTestSourcePathUse(stripped) {
  for (const match of stripped.matchAll(IOS_TEST_FILE_LITERAL)) {
    const before = stripped.slice(Math.max(0, match.index - 80), match.index);
    const after = stripped.slice(match.index + match[0].length, match.index + match[0].length + 4);
    const defaultArgument =
      /\b(?:file|filePath)\s*:\s*(?:StaticString|String)\s*=\s*$/.test(before) &&
      /^\s*[,)]/.test(after);
    if (!defaultArgument) {
      return { index: match.index };
    }
  }
  return null;
}

const IOS_VOICE_LIFECYCLE_GUARDED_PREFIXES = [
  "clients/apple/Oppi/App/",
  "clients/apple/Oppi/Features/",
  IOS_DEBUG_HARNESS_ROOT,
];
const IOS_VOICE_LIFECYCLE_ALLOWED_FILES = new Set([
  "clients/apple/Oppi/Features/Chat/Composer/ComposerShared.swift",
]);

// Cyclomatic-complexity lint disables in the timeline hot path are budgeted, not free.
const IOS_CYCLOMATIC_DISABLE_BUDGETS = [
  { file: "clients/apple/OppiCore/Runtime/TimelineReducer.swift", max: 1 },
  { file: "clients/apple/Oppi/Features/Chat/Output/ToolPresentationBuilder.swift", max: 0 },
  { file: "clients/apple/Oppi/Features/Chat/Timeline/Tool/ToolTimelineRowContent.swift", max: 0 },
];

// Per-file line budget. A new production source file over FILE_LINE_BUDGET_LIMIT fails. A file that
// was already bigger is frozen in FILE_LINE_BUDGET_BASELINE at its size, with a reason and an owner,
// and fails only once it grows more than FILE_LINE_BUDGET_GROWTH of its budget past it: ordinary
// edits do not trip the guard, a real regression does. When a file drops that far under its budget
// the guard asks for the lower number. Tests and the debug harness are measured and
// reported, never enforced: they follow their production owner, so their size is not a rule.
const FILE_LINE_BUDGET_RULE = "file-line-budget";
const FILE_LINE_BUDGET_LIMIT = 1500;
const FILE_LINE_BUDGET_GROWTH = 0.1;
const FILE_LINE_BUDGET_BASELINE = "scripts/file-line-budget-baseline.json";
const FILE_LINE_BUDGET_GENERATED_FILE = /\.generated\.(?:swift|ts)$/;
const FILE_LINE_BUDGET_SOURCES = {
  ios: {
    extension: ".swift",
    production: ["clients/apple/Oppi/", "clients/apple/OppiCore/", "clients/apple/Shared/"],
    reported: [
      "clients/apple/OppiTests/",
      "clients/apple/OppiUITests/",
      "clients/apple/OppiE2ETests/",
      "clients/apple/OppiPerfTests/",
      IOS_DEBUG_HARNESS_ROOT,
    ],
  },
  server: {
    extension: ".ts",
    production: ["server/src/", "server/plugins/"],
    reported: ["server/tests/"],
  },
};

// Apple's SpeechAnalyzer takes its contextual-strings hint before analysis starts: setContext
// must come before start(inputSequence:) in the on-device session's start().
const IOS_SPEECH_CONTEXT_ORDER = {
  file: "clients/apple/Oppi/Core/Services/AppleOnDeviceVoiceProvider.swift",
  sliceStart: "func start() async throws -> DictationStartTimings {",
  sliceEnd: "func stop() async {",
};

const IOS_VIEW_LAYER_PATH_PREFIXES = [
  "clients/apple/Oppi/Core/Views/",
  "clients/apple/Oppi/Features/Chat/Timeline/",
];

const IOS_FORBIDDEN_VIEW_NETWORK_TYPES = ["APIClient", "WebSocketClient"];

// Only the open owner system-opens URLs (browser preference, non-HTTP schemes).
const IOS_SYSTEM_URL_OPEN_ALLOWED_FILES = new Set(["clients/apple/Oppi/App/AppOpener.swift"]);
const IOS_IN_APP_BROWSER_ALLOWED_FILES = new Set([
  "clients/apple/Oppi/App/AppOpener.swift",
  "clients/apple/Oppi/Features/Settings/TailnetSettingsViewController.swift", // Authentication always stays in-app.
]);
// App Lock parking has one caller, so every open waits the same way.
const IOS_UNLOCK_DEFERRAL_ALLOWED_FILES = new Set([
  "clients/apple/Oppi/App/AppOpener.swift",
  "clients/apple/Oppi/Core/Services/AppLockService.swift", // definition
]);
const IOS_TIMELINE_ROOT = "clients/apple/Oppi/Features/Chat/Timeline/";
// Session rows take their status from server snapshots, which `SessionStore` applies; the client
// never derives it from events. The match is textual: any `.status` assignment other than to
// `self`, comments and strings ignored, so files that own a different `status` field are listed
// by name.
const IOS_SESSION_STATUS_ASSIGNMENT = /(?<!\bself\??)\.\s*status\s*=(?!=)/g;
const IOS_SESSION_STATUS_WRITER_ALLOWED_FILES = new Set([
  "clients/apple/Oppi/Core/Services/SessionStore.swift",
  // Not a Session: a schedule, a file-edit status view, tool-call rows.
  "clients/apple/Oppi/Features/Schedules/ScheduleDetailViewController.swift",
  "clients/apple/Oppi/Features/FileBrowser/Editing/WorkspaceFileEditChrome.swift",
  "clients/apple/OppiCore/Runtime/TimelineReducer.swift",
  "clients/apple/OppiCore/Runtime/LiveNestedToolCalls.swift",
]);

// View-layer files receive explicit values and actions from composition. They must not hold the
// connection or reach transport or shared stores through it. Each entry is a way the timeline used to
// reach app services (direct type, coordinator lookup, or a member/environment key on the connection).
const IOS_FORBIDDEN_VIEW_CONNECTION_ACCESS = [
  { label: "ServerConnection", pattern: /\bServerConnection\b/ },
  { label: "ConnectionCoordinator", pattern: /\bConnectionCoordinator\b/ },
  { label: "apiClient (member, key path, or binding)", pattern: /\bapiClient\b/ },
  { label: "wsClient", pattern: /\bwsClient\b/ },
  { label: "SessionStore / sessionStore", pattern: /\b[sS]essionStore\b/ },
  { label: "WorkspaceStore / workspaceStore", pattern: /\b[wW]orkspaceStore\b/ },
];

const GENERIC_EXTENSION_SURFACE_IDENTITY_BRANCH_FULL_FILES = new Set([
  "clients/apple/Oppi/Features/Chat/Support/ExtensionSurfacePanel.swift",
  "clients/apple/Oppi/App/Panes/ExtensionPanelPill.swift",
  "clients/apple/Oppi/App/Panes/ExtensionPanelViewController.swift",
  "clients/apple/Oppi/Features/Chat/Support/ExtensionNativeBlockViews.swift",
  "clients/apple/OppiCore/Runtime/ExtensionNativeBlockPresentation.swift",
  "clients/apple/Oppi/Core/Networking/ServerConnection+MessageRouter.swift",
  "clients/apple/Oppi/Core/Networking/ServerConnection+AppEvents.swift",
  "clients/apple/OppiCore/Runtime/ExtensionSurfaceState.swift",
  "clients/apple/OppiCore/Models/ExtensionUIWireDecoding.swift",
  "clients/apple/OppiCore/Models/ServerMessage.swift",
  "server/src/app-event-stream.ts",
  "server/src/extension-ui-contract.ts",
  "server/src/extension-ui-state.ts",
  "server/src/pi-tui-mirror-runtime.ts",
  "server/src/sdk-ui-bridge.ts",
  "server/src/durable-ui-projection.ts",
  "server/src/durable-ui.ts",
  "server/src/session-attention.ts",
  "server/src/stream.ts",
]);

const GENERIC_EXTENSION_SURFACE_IDENTITY_BRANCH_RANGES = [
  {
    file: "pi-extensions/oppi-mirror/extensions/oppi-mirror.ts",
    startMarker: "function installExtensionUIProxy",
    endMarker: "  function renderIndicator",
  },
];

const IOS_COLD_LIST_PROJECTION_CONSUMER_PATH_PREFIXES = [
  "clients/apple/Oppi/Features/Workspaces/",
  "clients/apple/Oppi/Features/QuickSession/",
];

const IOS_ISOLATED_STORES = [
  { file: "clients/apple/Oppi/Core/Services/SessionStore.swift", typeName: "SessionStore" },
  { file: "clients/apple/Oppi/Core/Services/WorkspaceStore.swift", typeName: "WorkspaceStore" },
  {
    file: "clients/apple/OppiCore/Stores/AskRequestStore.swift",
    typeName: "AskRequestStore",
  },
  {
    file: "clients/apple/OppiCore/Stores/MessageQueueStore.swift",
    typeName: "MessageQueueStore",
  },
  {
    file: "clients/apple/OppiCore/Stores/ReviewCommentStore.swift",
    typeName: "ReviewCommentStore",
  },
  {
    file: "clients/apple/OppiCore/Stores/FileIndexStore.swift",
    typeName: "FileIndexStore",
  },
  {
    file: "clients/apple/OppiCore/Stores/GitStatusStore.swift",
    typeName: "GitStatusStore",
  },
];

export function normalizeRepoPath(filePath) {
  return filePath.split(path.sep).join("/");
}

function listFilesRecursively(dir, extension, files = []) {
  if (!existsSync(dir)) {
    return files;
  }

  const entries = readdirSync(dir, { withFileTypes: true }).sort((a, b) =>
    a.name.localeCompare(b.name),
  );

  for (const entry of entries) {
    const fullPath = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      listFilesRecursively(fullPath, extension, files);
      continue;
    }

    if (entry.isFile() && fullPath.endsWith(extension)) {
      files.push(fullPath);
    }
  }

  return files;
}

function readImportEntriesFromFile(filePath) {
  const source = readFileSync(filePath, "utf8");
  const sourceFile = ts.createSourceFile(filePath, source, ts.ScriptTarget.Latest, true);
  const imports = [];

  function pushImport(node, specifier) {
    const start = node.getStart(sourceFile);
    const { line, character } = sourceFile.getLineAndCharacterOfPosition(start);
    imports.push({
      specifier,
      line: line + 1,
      column: character + 1,
    });
  }

  function visit(node) {
    if ((ts.isImportDeclaration(node) || ts.isExportDeclaration(node)) && node.moduleSpecifier) {
      if (ts.isStringLiteralLike(node.moduleSpecifier)) {
        pushImport(node.moduleSpecifier, node.moduleSpecifier.text);
      }
    }

    // `import("./x.js").Name` in a type.
    if (
      ts.isImportTypeNode(node) &&
      ts.isLiteralTypeNode(node.argument) &&
      ts.isStringLiteralLike(node.argument.literal)
    ) {
      pushImport(node.argument.literal, node.argument.literal.text);
    }

    if (ts.isImportEqualsDeclaration(node) && ts.isExternalModuleReference(node.moduleReference)) {
      const expression = node.moduleReference.expression;
      if (expression && ts.isStringLiteralLike(expression)) {
        pushImport(expression, expression.text);
      }
    }

    if (
      ts.isCallExpression(node) &&
      node.expression.kind === ts.SyntaxKind.ImportKeyword &&
      node.arguments.length >= 1 &&
      ts.isStringLiteralLike(node.arguments[0])
    ) {
      pushImport(node.arguments[0], node.arguments[0].text);
    }

    ts.forEachChild(node, visit);
  }

  visit(sourceFile);

  return imports.sort((a, b) => {
    if (a.line !== b.line) {
      return a.line - b.line;
    }

    if (a.column !== b.column) {
      return a.column - b.column;
    }

    return a.specifier.localeCompare(b.specifier);
  });
}

export function readImportsFromFile(filePath) {
  return readImportEntriesFromFile(filePath).map((entry) => entry.specifier);
}

export function resolveRelativeModule(repoRoot, importerRelativePath, specifier) {
  if (!specifier.startsWith(".")) {
    return null;
  }

  const importerAbsolutePath = path.join(repoRoot, importerRelativePath);
  const rawResolved = path.resolve(path.dirname(importerAbsolutePath), specifier);

  const extension = path.extname(rawResolved);
  const candidates = [];

  if (extension.length > 0) {
    candidates.push(rawResolved);

    if ([".js", ".mjs", ".cjs"].includes(extension)) {
      candidates.push(rawResolved.slice(0, -extension.length) + ".ts");
      candidates.push(rawResolved.slice(0, -extension.length) + ".tsx");
      candidates.push(rawResolved.slice(0, -extension.length) + ".mts");
      candidates.push(rawResolved.slice(0, -extension.length) + ".cts");
    }
  } else {
    candidates.push(rawResolved);
    candidates.push(`${rawResolved}.ts`);
    candidates.push(`${rawResolved}.tsx`);
    candidates.push(`${rawResolved}.mts`);
    candidates.push(`${rawResolved}.cts`);
    candidates.push(`${rawResolved}.js`);
    candidates.push(`${rawResolved}.mjs`);
    candidates.push(path.join(rawResolved, "index.ts"));
    candidates.push(path.join(rawResolved, "index.tsx"));
    candidates.push(path.join(rawResolved, "index.js"));
  }

  for (const candidate of candidates) {
    if (!existsSync(candidate)) {
      continue;
    }

    return normalizeRepoPath(path.relative(repoRoot, candidate));
  }

  return normalizeRepoPath(path.relative(repoRoot, rawResolved));
}

function isServerSourceFile(filePath) {
  return filePath.startsWith("server/src/") && filePath.endsWith(".ts");
}

function isServerSessionRuntimeFile(filePath) {
  return (
    filePath === SERVER_SESSION_FACADE_FILE || /server\/src\/session-[^/]+\.ts$/.test(filePath)
  );
}

function isServerRouteFile(filePath) {
  return filePath.startsWith("server/src/routes/") && filePath.endsWith(".ts");
}

function isServerCliAppStateApiFirstFile(filePath) {
  return (
    SERVER_CLI_APP_STATE_API_FIRST_FILES.has(filePath) ||
    SERVER_CLI_APP_STATE_API_FIRST_PREFIXES.some((prefix) => filePath.startsWith(prefix))
  );
}

function isServerCliAppStateDbImportTarget(filePath) {
  return (
    SERVER_CLI_APP_STATE_DB_IMPORT_TARGETS.has(filePath) ||
    filePath.startsWith("server/src/storage/") ||
    filePath.startsWith(`${SERVER_SHARED_ROOT}storage/`)
  );
}

function sortArchitectureViolations(violations) {
  return [...violations].sort((a, b) => {
    const aFile = a.file ?? a.importer ?? "";
    const bFile = b.file ?? b.importer ?? "";

    if (aFile !== bFile) {
      return aFile.localeCompare(bFile);
    }

    if ((a.line ?? 1) !== (b.line ?? 1)) {
      return (a.line ?? 1) - (b.line ?? 1);
    }

    if ((a.column ?? 1) !== (b.column ?? 1)) {
      return (a.column ?? 1) - (b.column ?? 1);
    }

    if (a.rule !== b.rule) {
      return a.rule.localeCompare(b.rule);
    }

    return (a.target ?? "").localeCompare(b.target ?? "");
  });
}

function makeServerViolation({ rule, importer, target, line, column, reason, remediation }) {
  return {
    rule,
    file: importer,
    importer,
    target,
    line,
    column,
    reason,
    remediation,
    guide: SERVER_ARCHITECTURE_GUIDE,
  };
}

function countSourceLines(absolutePath) {
  const source = readFileSync(absolutePath, "utf8");
  if (source.length === 0) {
    return 0;
  }

  const lines = source.split("\n");
  // A trailing newline ends the last line; it does not start another one.
  return lines[lines.length - 1] === "" ? lines.length - 1 : lines.length;
}

function fileLineBudgetAllowance(budget) {
  return Math.floor(budget * FILE_LINE_BUDGET_GROWTH);
}

/**
 * The frozen per-file budgets, keyed by repo-relative path. A malformed or missing baseline is a
 * guard error: the ratchet is the point, so it fails loudly instead of enforcing the default limit
 * on files that are legitimately bigger today.
 */
function readFileLineBudgetBaseline(repoRoot) {
  const absolutePath = path.join(repoRoot, FILE_LINE_BUDGET_BASELINE);
  if (!existsSync(absolutePath)) {
    return {};
  }

  let parsed;
  try {
    parsed = JSON.parse(readFileSync(absolutePath, "utf8"));
  } catch (error) {
    throw new Error(
      `${FILE_LINE_BUDGET_BASELINE} is not valid JSON: ${error instanceof Error ? error.message : String(error)}`,
    );
  }

  const files = parsed?.files;
  if (!files || typeof files !== "object" || Array.isArray(files)) {
    throw new Error(`${FILE_LINE_BUDGET_BASELINE} must hold a "files" object of budgets.`);
  }

  return files;
}

/**
 * Per-file line budget violations and notices for one scope. `violations` fail the check;
 * `notices` are printed: a budget that can go down, plus the test and harness sizes that the rule
 * measures but does not enforce. Both come from the same scan, so they share one file list.
 */
export function findFileLineBudgetViolations(repoRoot, scope) {
  const sources = FILE_LINE_BUDGET_SOURCES[scope];
  if (!sources) {
    throw new Error(`findFileLineBudgetViolations does not run for scope: ${scope}`);
  }

  const baseline = readFileLineBudgetBaseline(repoRoot);
  const violations = [];
  const notices = [];

  const push = ({ file, line, reason, remediation }) => {
    violations.push(
      scope === "server"
        ? makeServerViolation({
            rule: FILE_LINE_BUDGET_RULE,
            importer: file,
            target: undefined,
            line,
            column: 1,
            reason,
            remediation,
          })
        : makeIosViolation({
            rule: FILE_LINE_BUDGET_RULE,
            file,
            line,
            column: 1,
            reason,
            remediation,
          }),
    );
  };

  const listFiles = (roots) =>
    roots
      .flatMap((root) => listFilesRecursively(path.join(repoRoot, root), sources.extension))
      .map((absolutePath) => normalizeRepoPath(path.relative(repoRoot, absolutePath)))
      .filter((file) => !FILE_LINE_BUDGET_GENERATED_FILE.test(file))
      .sort();

  const productionFiles = new Map();
  const reportedFiles = [];
  for (const file of listFiles(sources.production)) {
    // server/src may not hold tests; the server-test-placement rule reports them, and their size
    // is reported here rather than enforced.
    if (scope === "server" && file.endsWith(".test.ts")) {
      reportedFiles.push(file);
      continue;
    }
    productionFiles.set(file, countSourceLines(path.join(repoRoot, file)));
  }
  reportedFiles.push(...listFiles(sources.reported));

  const allProductionRoots = [
    ...FILE_LINE_BUDGET_SOURCES.ios.production,
    ...FILE_LINE_BUDGET_SOURCES.server.production,
  ];
  const budgetedFiles = new Set();

  for (const file of Object.keys(baseline).sort()) {
    if (!allProductionRoots.some((root) => file.startsWith(root))) {
      push({
        file,
        line: 1,
        reason:
          "A budget entry must name a production source file; tests and the debug harness are reported, not enforced.",
        remediation: `Remove the entry from ${FILE_LINE_BUDGET_BASELINE}, or move the budget onto the production files it actually covers.`,
      });
      continue;
    }

    if (!sources.production.some((root) => file.startsWith(root))) {
      // Another scope's frozen file; that scope checks it.
      continue;
    }

    const entry = baseline[file];
    const budget = entry?.budget;
    const metadata =
      typeof entry?.reason === "string" &&
      entry.reason.trim() !== "" &&
      typeof entry?.owner === "string" &&
      entry.owner.trim() !== "";

    if (!metadata || !Number.isInteger(budget) || budget <= FILE_LINE_BUDGET_LIMIT) {
      push({
        file,
        line: 1,
        reason: `A frozen budget is the file's size, an integer above ${FILE_LINE_BUDGET_LIMIT}, with a reason and an owner.`,
        remediation: `Rewrite the entry in ${FILE_LINE_BUDGET_BASELINE}: {"budget": <integer above ${FILE_LINE_BUDGET_LIMIT}>, "reason": "...", "owner": "..."}.`,
      });
      continue;
    }

    budgetedFiles.add(file);
    const lines = productionFiles.get(file);

    if (lines === undefined) {
      push({
        file,
        line: 1,
        reason: "A frozen file budget is listed here but the file is gone.",
        remediation: `Remove the entry from ${FILE_LINE_BUDGET_BASELINE} when the split or rename lands in the same commit.`,
      });
      continue;
    }

    const allowance = fileLineBudgetAllowance(budget);
    if (lines > budget + allowance) {
      push({
        file,
        line: budget + allowance + 1,
        reason: `${file} has ${lines} lines; its frozen budget is ${budget} and it may grow ${allowance} lines past that.`,
        remediation:
          "Split the file, or raise the budget deliberately in " +
          `${FILE_LINE_BUDGET_BASELINE} with a reason. The budget only goes down.`,
      });
      continue;
    }

    if (budget - lines >= allowance) {
      notices.push(
        lines <= FILE_LINE_BUDGET_LIMIT
          ? `${file} is ${lines} lines, under the ${FILE_LINE_BUDGET_LIMIT}-line limit: drop its entry from ${FILE_LINE_BUDGET_BASELINE}.`
          : `${file} is ${lines} lines, ${budget - lines} under its ${budget} budget: lower the budget to ${lines}.`,
      );
    }
  }

  for (const [file, lines] of productionFiles) {
    if (budgetedFiles.has(file) || lines <= FILE_LINE_BUDGET_LIMIT) {
      continue;
    }

    push({
      file,
      line: FILE_LINE_BUDGET_LIMIT + 1,
      reason: `${file} has ${lines} lines; production sources stay at or under ${FILE_LINE_BUDGET_LIMIT}.`,
      remediation:
        "Split it into files that each own one responsibility. If it has to stay one file, " +
        `freeze it in ${FILE_LINE_BUDGET_BASELINE} in the same commit: ` +
        `{"budget": ${lines}, "reason": "...", "owner": "..."}.`,
    });
  }

  const reportedOverLimit = reportedFiles
    .map((file) => ({ file, lines: countSourceLines(path.join(repoRoot, file)) }))
    .filter((entry) => entry.lines > FILE_LINE_BUDGET_LIMIT)
    .sort((a, b) => b.lines - a.lines || a.file.localeCompare(b.file));
  const reportedLines = reportedOverLimit.reduce((total, entry) => total + entry.lines, 0);
  const largest = reportedOverLimit[0];

  notices.push(
    largest
      ? `file line budget (${scope}): tests and the debug harness are reported, not enforced; ${reportedOverLimit.length} over ${FILE_LINE_BUDGET_LIMIT} lines, ${reportedLines} lines together, largest ${largest.file} at ${largest.lines}.`
      : `file line budget (${scope}): tests and the debug harness are reported, not enforced; none is over ${FILE_LINE_BUDGET_LIMIT} lines.`,
  );

  return { violations, notices };
}

export function findServerPluginImportViolations(repoRoot, files = undefined) {
  const candidateFiles = (
    files ??
    listFilesRecursively(path.join(repoRoot, "server", "plugins"), ".ts").map((absolutePath) =>
      normalizeRepoPath(path.relative(repoRoot, absolutePath)),
    )
  )
    .map(normalizeRepoPath)
    .filter((file) => file.startsWith("server/plugins/") && file.endsWith(".ts"))
    .filter((file) => !SERVER_PLUGIN_UPSTREAM_IMPORT_ALLOWED_FILES.has(file))
    .sort();

  const violations = [];
  for (const importer of candidateFiles) {
    const absolutePath = path.join(repoRoot, importer);
    if (!existsSync(absolutePath)) continue;
    const facet = SERVER_PLUGIN_FACET.test(importer);
    for (const entry of readImportEntriesFromFile(absolutePath)) {
      if (facet) {
        if (isAllowedPluginFacetImport(importer, entry.specifier)) continue;
        violations.push(
          makeServerViolation({
            rule: "plugin-facet-imports",
            importer,
            target: entry.specifier,
            line: entry.line,
            column: entry.column,
            reason:
              "A plugin's server.ts imports only oppi/v1, oppi/v1/schema, node:*, its own files, and other plugins' contract.ts.",
            remediation:
              "Import it from oppi/v1; export what is missing from server/src/oppi-v1.ts by name.",
          }),
        );
        continue;
      }
      // A plugin's tests may read the server's internals; its code reaches them through oppi/v1.
      if (!importer.endsWith(".test.ts") && reachesServerSource(importer, entry.specifier)) {
        violations.push(
          makeServerViolation({
            rule: "plugin-server-imports",
            importer,
            target: entry.specifier,
            line: entry.line,
            column: entry.column,
            reason: "Plugin code reaches the server only through oppi/v1, types included.",
            remediation:
              "Import it from oppi/v1; export what is missing from server/src/oppi-v1.ts by name.",
          }),
        );
        continue;
      }
      if (!SERVER_PLUGIN_UPSTREAM_IMPORT.test(entry.specifier)) continue;
      violations.push(
        makeServerViolation({
          rule: "plugin-upstream-imports",
          importer,
          target: entry.specifier,
          line: entry.line,
          column: entry.column,
          reason: "Plugin code imports upstream Pi packages only through oppi/v1.",
          remediation:
            "Import it from oppi/v1 (schema builders from oppi/v1/schema); re-export what is missing from server/src/oppi-v1.ts.",
        }),
      );
    }
  }
  return violations;
}

/** Holds `server/src/shared/` to itself, and the Pi Roam plugins to `server/src/shared/`. */
export function findSharedPackageViolations(repoRoot) {
  const listSources = (root) =>
    [".ts", ".mts", ".js", ".mjs"]
      .flatMap((extension) => listFilesRecursively(path.join(repoRoot, root), extension))
      .map((absolutePath) => normalizeRepoPath(path.relative(repoRoot, absolutePath)))
      .filter((file) => !file.includes("/node_modules/") && !ROAM_PLUGIN_BUNDLES.has(file));

  const violations = [];
  const push = (rule, importer, target, entry, reason, remediation) =>
    violations.push(
      makeServerViolation({
        rule,
        importer,
        target,
        line: entry.line,
        column: entry.column,
        reason,
        remediation,
      }),
    );

  const sharedFiles = listSources(SERVER_SHARED_ROOT);
  const packages =
    sharedFiles.length === 0
      ? {}
      : JSON.parse(readFileSync(path.join(repoRoot, SERVER_SHARED_ROOT, "package.json"), "utf8"))
          .peerDependencies;
  for (const importer of sharedFiles) {
    for (const entry of readImportEntriesFromFile(path.join(repoRoot, importer))) {
      const { specifier } = entry;
      const target = resolveRelativeModule(repoRoot, importer, specifier);
      const allowed =
        target === null
          ? specifier.startsWith("node:") ||
            Object.hasOwn(packages, /^(?:@[^/]+\/)?[^/]+/.exec(specifier)?.[0] ?? "")
          : target.startsWith(SERVER_SHARED_ROOT);
      if (allowed) continue;
      push(
        "shared-standalone",
        importer,
        target ?? specifier,
        entry,
        "server/src/shared/ imports only itself, node:*, and the packages its package.json lists, types included.",
        "Move the module into server/src/shared/ when it stands alone too; otherwise split it, or pass what is needed in behind a small interface.",
      );
    }
  }

  for (const importer of ROAM_PLUGIN_ROOTS.flatMap(listSources)) {
    for (const entry of readImportEntriesFromFile(path.join(repoRoot, importer))) {
      const target = resolveRelativeModule(repoRoot, importer, entry.specifier);
      if (!target?.startsWith("server/") || target.startsWith(SERVER_SHARED_ROOT)) continue;
      push(
        "roam-shared-only",
        importer,
        target,
        entry,
        "A Pi Roam plugin takes only server/src/shared/ from the server.",
        "Move the module into server/src/shared/, split first if it needs the rest of the server.",
      );
    }
  }
  return sortArchitectureViolations(violations);
}

export function findServerLayerViolations(repoRoot, files = undefined) {
  const candidateFiles = (
    files ??
    listFilesRecursively(path.join(repoRoot, "server", "src"), ".ts").map((absolutePath) =>
      normalizeRepoPath(path.relative(repoRoot, absolutePath)),
    )
  )
    .map(normalizeRepoPath)
    .filter(isServerSourceFile)
    .sort();

  const violations = [];

  for (const importer of candidateFiles) {
    const absolutePath = path.join(repoRoot, importer);
    if (!existsSync(absolutePath)) {
      continue;
    }

    if (importer.endsWith(".test.ts")) {
      violations.push(
        makeServerViolation({
          rule: "server-test-placement",
          importer,
          target: "server/tests/**",
          line: 1,
          column: 1,
          reason: "Server tests should not live under server/src.",
          remediation:
            "Move the test into server/tests/** and import production code from ../src/**.",
        }),
      );
      continue;
    }

    const rawSource = readFileSync(absolutePath, "utf8");
    const strippedSource = stripCommentsAndStrings(rawSource, { preserveStrings: true });
    const runtimeCheck = findFirstPiTuiRuntimeOwnershipCheck(strippedSource);
    if (runtimeCheck && !SERVER_PI_TUI_RUNTIME_CHECK_ALLOWED_FILES.has(importer)) {
      const location = lineAndColumnForIndex(strippedSource, runtimeCheck.index);
      violations.push(
        makeServerViolation({
          rule: "pi-tui-runtime-ownership-boundary",
          importer,
          target: 'runtime == "pi-tui" or runtime = "pi-tui"',
          line: location.line,
          column: location.column,
          reason: "Pi TUI ownership checks must stay inside runtime or session lifecycle modules.",
          remediation:
            "Return semantic capabilities or typed results from SessionLifecycleService instead of branching on session.runtime in this module.",
        }),
      );
    }

    if (
      !SERVER_SESSION_STATUS_WRITER_ALLOWED_FILES.has(importer) &&
      !SERVER_SESSION_STATUS_WRITER_ALLOWED_PREFIXES.some((prefix) => importer.startsWith(prefix))
    ) {
      for (const assignment of strippedSource.matchAll(SERVER_SESSION_STATUS_ASSIGNMENT)) {
        const location = lineAndColumnForIndex(strippedSource, assignment.index);
        violations.push(
          makeServerViolation({
            rule: "session-status-writer",
            importer,
            target: "Session.status",
            line: location.line,
            column: location.column,
            reason: "Only session-lifecycle-state.ts assigns a session's status.",
            remediation:
              "Apply a lifecycle event with applyLifecycle(session, event). If this `status` is not a Session's, add the file to SERVER_SESSION_STATUS_WRITER_ALLOWED_FILES.",
          }),
        );
      }
    }

    const piLocate = SERVER_PI_PACKAGE_LOCATE.exec(strippedSource);
    if (piLocate && importer !== SERVER_PI_PRIVATE_FILE) {
      const location = lineAndColumnForIndex(strippedSource, piLocate.index);
      violations.push(
        makeServerViolation({
          rule: "pi-private-boundary",
          importer,
          target: "@earendil-works/pi-coding-agent dist",
          line: location.line,
          column: location.column,
          reason: "Pi code its package root does not export is loaded only through pi-private.ts.",
          remediation:
            "Use importPiDist or PI_PACKAGE_ENTRY from server/src/pi-private.ts instead of locating Pi's package or copying its code.",
        }),
      );
    }

    if (!SERVER_CONFIG_UPDATE_ALLOWED_PREFIXES.some((prefix) => importer.startsWith(prefix))) {
      SERVER_CONFIG_UPDATE_CALL.lastIndex = 0;
      const updateCall = SERVER_CONFIG_UPDATE_CALL.exec(strippedSource);
      if (updateCall) {
        const location = lineAndColumnForIndex(strippedSource, updateCall.index);
        violations.push(
          makeServerViolation({
            rule: "config-update-boundary",
            importer,
            target: "ConfigStore.updateConfig",
            line: location.line,
            column: location.column,
            reason:
              "updateConfig writes unvalidated config; only storage/** and settings/** may call it.",
            remediation:
              "Save a declared setting through its settings registry definition and applySetting in server/src/settings/**, or use Storage.mutateConfig for a locked read-merge-write.",
          }),
        );
      }
    }

    const importEntries = readImportEntriesFromFile(absolutePath);

    if (importer === SERVER_TYPES_CONTRACT_FILE) {
      for (const entry of importEntries) {
        if (
          entry.specifier.startsWith(SERVER_TYPES_CONTRACT_BARREL_PREFIX) ||
          entry.specifier === SERVER_TYPES_CONTRACT_SHARED_BARREL
        ) {
          continue;
        }

        violations.push(
          makeServerViolation({
            rule: "types-protocol-leaf",
            importer,
            target: entry.specifier,
            line: entry.line,
            column: entry.column,
            reason: "types.ts is the stable protocol barrel and may only re-export type modules.",
            remediation:
              "Move shared type definitions into server/src/types/ and re-export them from server/src/types.ts.",
          }),
        );
      }
    }

    for (const entry of importEntries) {
      if (entry.specifier === "@earendil-works/pi-ai/compat") {
        violations.push(
          makeServerViolation({
            rule: "pi-ai-compat-boundary",
            importer,
            target: entry.specifier,
            line: entry.line,
            column: entry.column,
            reason: "Oppi server code must use provider-owned Pi model APIs.",
            remediation:
              "Use ModelRuntime for configured model/auth requests or @earendil-works/pi-ai/providers/all for static built-in catalog reads.",
          }),
        );
      }

      const target = resolveRelativeModule(repoRoot, importer, entry.specifier);
      if (target === null) {
        continue;
      }

      if (isServerCliAppStateApiFirstFile(importer) && isServerCliAppStateDbImportTarget(target)) {
        violations.push(
          makeServerViolation({
            rule: "cli-app-state-api-first",
            importer,
            target,
            line: entry.line,
            column: entry.column,
            reason:
              "CLI app-state commands must get Oppi state through the local HTTP API, not direct or transitive SQLite storage imports.",
            remediation:
              "Use the thin CLI connection config reader for local token/TLS settings and call local API helpers for app state.",
          }),
        );
      }

      if (
        target === SERVER_MIRROR_SESSION_RESUME_FILE &&
        !SERVER_MIRROR_RESUME_IMPORT_ALLOWED_FILES.has(importer)
      ) {
        violations.push(
          makeServerViolation({
            rule: "mirror-resume-boundary",
            importer,
            target,
            line: entry.line,
            column: entry.column,
            reason:
              "Mirror resume/promotion policy must be owned by the session lifecycle service.",
            remediation:
              "Call SessionLifecycleService open/resume methods instead of importing mirror-session-resume directly.",
          }),
        );
      }

      if (
        importer !== SERVER_COMPOSITION_ROOT &&
        importer !== SERVER_ENTRY_FILE &&
        target === SERVER_COMPOSITION_ROOT
      ) {
        violations.push(
          makeServerViolation({
            rule: "single-composition-root",
            importer,
            target,
            line: entry.line,
            column: entry.column,
            reason: "Only server/src/server.ts may act as the composition root.",
            remediation:
              "Inject dependencies from server.ts instead of importing server.ts from lower layers.",
          }),
        );
      }

      if (
        isServerRouteFile(importer) &&
        isServerRouteFile(target) &&
        !SERVER_ROUTE_TO_ROUTE_ALLOWED_IMPORTERS.has(importer) &&
        !SERVER_ROUTE_TO_ROUTE_ALLOWED_TARGETS.has(target)
      ) {
        violations.push(
          makeServerViolation({
            rule: "route-to-route-boundary",
            importer,
            target,
            line: entry.line,
            column: entry.column,
            reason: "Concrete route modules must not depend on each other.",
            remediation:
              "Move shared route-independent policy into server/src modules, or compose route handlers from routes/index.ts.",
          }),
        );
      }

      if (
        importer !== SERVER_COMPOSITION_ROOT &&
        !importer.startsWith("server/src/routes/") &&
        target.startsWith("server/src/routes/")
      ) {
        violations.push(
          makeServerViolation({
            rule: "route-boundary",
            importer,
            target,
            line: entry.line,
            column: entry.column,
            reason: "Core modules must not depend on route handlers.",
            remediation:
              "Route code should stay at the HTTP boundary. Move shared logic into non-route modules.",
          }),
        );
      }

      if (path.basename(importer).startsWith("session-") && target === SERVER_SESSION_FACADE_FILE) {
        violations.push(
          makeServerViolation({
            rule: "session-facade-direction",
            importer,
            target,
            line: entry.line,
            column: entry.column,
            reason: "session-* modules must not import the sessions.ts facade.",
            remediation:
              "Move shared orchestration into session coordinators or injected interfaces.",
          }),
        );
      }

      if (importer.startsWith("server/src/storage/")) {
        const importsRouteModule = target.startsWith("server/src/routes/");
        const importsStreamModule = target === "server/src/stream.ts";
        const importsSessionModule = isServerSessionRuntimeFile(target);

        if (importsRouteModule || importsStreamModule || importsSessionModule) {
          violations.push(
            makeServerViolation({
              rule: "storage-leaf-layer",
              importer,
              target,
              line: entry.line,
              column: entry.column,
              reason: "storage/* modules must remain infrastructure leaf modules.",
              remediation:
                "Move orchestration to higher layers and keep storage modules focused on persistence.",
            }),
          );
        }
      }
    }
  }

  const genericExtensionFiles = files
    ? files.map(normalizeRepoPath)
    : genericExtensionSurfaceIdentityBranchFiles({ swift: false });
  violations.push(
    ...findGenericExtensionSurfaceIdentityBranchViolations(
      repoRoot,
      genericExtensionFiles,
      (violation) =>
        makeServerViolation({
          ...violation,
          importer: violation.file,
          target: "extension identity literal",
        }),
    ),
  );

  return sortArchitectureViolations(violations);
}

function lineAndColumnForIndex(source, index) {
  let line = 1;
  let column = 1;

  const end = Math.max(0, Math.min(index, source.length));
  for (let cursor = 0; cursor < end; cursor += 1) {
    if (source[cursor] === "\n") {
      line += 1;
      column = 1;
      continue;
    }

    column += 1;
  }

  return { line, column };
}

/**
 * Replace comments, and Swift string literals unless `preserveStrings` is true, with spaces.
 * Newlines and offsets stay in place so rule matches map back to source lines.
 */
export function stripCommentsAndStrings(source, { preserveStrings = false } = {}) {
  let output = "";
  let index = 0;
  let state = "code";
  let quote = "";
  let blockCommentDepth = 0;

  while (index < source.length) {
    const char = source[index];
    const next = source[index + 1] ?? "";
    const nextTwo = source[index + 2] ?? "";

    if (state === "line-comment") {
      if (char === "\n") {
        output += "\n";
        state = "code";
      } else {
        output += " ";
      }
      index += 1;
      continue;
    }

    if (state === "block-comment") {
      if (char === "/" && next === "*") {
        blockCommentDepth += 1;
        output += "  ";
        index += 2;
        continue;
      }

      if (char === "*" && next === "/") {
        blockCommentDepth -= 1;
        output += "  ";
        index += 2;
        if (blockCommentDepth === 0) {
          state = "code";
        }
        continue;
      }

      output += char === "\n" ? "\n" : " ";
      index += 1;
      continue;
    }

    if (state === "string") {
      if (preserveStrings) {
        output += char;
        index += 1;

        if (char === "\\") {
          if (index < source.length) {
            output += source[index];
            index += 1;
          }
          continue;
        }

        if (char === quote) {
          state = "code";
          quote = "";
        }
        continue;
      }

      if (char === "\\") {
        output += " ";
        index += 1;
        if (index < source.length) {
          output += source[index] === "\n" ? "\n" : " ";
          index += 1;
        }
        continue;
      }

      output += char === "\n" ? "\n" : " ";
      index += 1;

      if (char === '"') {
        state = "code";
      }
      continue;
    }

    if (!preserveStrings && state === "multiline-string") {
      if (char === '"' && next === '"' && nextTwo === '"') {
        output += "   ";
        index += 3;
        state = "code";
        continue;
      }

      output += char === "\n" ? "\n" : " ";
      index += 1;
      continue;
    }

    if (char === "/" && next === "/") {
      output += "  ";
      index += 2;
      state = "line-comment";
      continue;
    }

    if (char === "/" && next === "*") {
      output += "  ";
      index += 2;
      blockCommentDepth = 1;
      state = "block-comment";
      continue;
    }

    if (preserveStrings) {
      if (char === '"' || char === "'" || char === "`") {
        output += char;
        index += 1;
        quote = char;
        state = "string";
        continue;
      }
    } else {
      if (char === '"' && next === '"' && nextTwo === '"') {
        output += "   ";
        index += 3;
        state = "multiline-string";
        continue;
      }

      if (char === '"') {
        output += " ";
        index += 1;
        state = "string";
        continue;
      }
    }

    output += char;
    index += 1;
  }

  return output;
}

const IDENTITY_BRANCH_EXPRESSION = String.raw`(?:\b(?:\w+\.)*(?:tool|toolName|statusKey|widgetKey|extensionScopeId|extensionDisplayName)\b)`;
const KEY_ALIAS_BRANCH_EXPRESSION = String.raw`(?:\bkey\b)`;
const STRING_LITERAL_EXPRESSION = String.raw`(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')`;

const PI_TUI_RUNTIME_OWNERSHIP_PATTERNS = [
  /(?:\b[\w$.)\]]+\s*(?:\?\.|\.)\s*)?\bruntime\s*(?:={2,3}|!={1,2})\s*["']pi-tui["']/g,
  /["']pi-tui["']\s*(?:={2,3}|!={1,2})\s*(?:\b[\w$.)\]]+\s*(?:\?\.|\.)\s*)?\bruntime\b/g,
  /(?:\b[\w$.)\]]+\s*(?:\?\.|\.)\s*)?\bruntime\s*=\s*["']pi-tui["']/g,
];

function findFirstPiTuiRuntimeOwnershipCheck(source) {
  let firstMatch = null;
  for (const pattern of PI_TUI_RUNTIME_OWNERSHIP_PATTERNS) {
    pattern.lastIndex = 0;
    const match = pattern.exec(source);
    if (!match) {
      continue;
    }

    if (!firstMatch || match.index < firstMatch.index) {
      firstMatch = { text: match[0], index: match.index };
    }
  }

  return firstMatch;
}

const GENERIC_EXTENSION_IDENTITY_BRANCH_PATTERNS = [
  new RegExp(
    String.raw`${IDENTITY_BRANCH_EXPRESSION}\s*(?:={2,3}|!={1,2})\s*${STRING_LITERAL_EXPRESSION}`,
    "g",
  ),
  new RegExp(
    String.raw`${STRING_LITERAL_EXPRESSION}\s*(?:={2,3}|!={1,2})\s*${IDENTITY_BRANCH_EXPRESSION}`,
    "g",
  ),
  new RegExp(
    String.raw`${KEY_ALIAS_BRANCH_EXPRESSION}\s*(?:={2,3}|!={1,2})\s*${STRING_LITERAL_EXPRESSION}`,
    "g",
  ),
  new RegExp(
    String.raw`${STRING_LITERAL_EXPRESSION}\s*(?:={2,3}|!={1,2})\s*${KEY_ALIAS_BRANCH_EXPRESSION}`,
    "g",
  ),
  new RegExp(
    String.raw`switch\s+(?:\([^)]*${IDENTITY_BRANCH_EXPRESSION}[^)]*\)|${IDENTITY_BRANCH_EXPRESSION})[\s\S]{0,800}?\bcase\s+${STRING_LITERAL_EXPRESSION}`,
    "g",
  ),
  new RegExp(
    String.raw`switch\s+(?:\([^)]*${KEY_ALIAS_BRANCH_EXPRESSION}[^)]*\)|${KEY_ALIAS_BRANCH_EXPRESSION})[\s\S]{0,800}?\bcase\s+${STRING_LITERAL_EXPRESSION}`,
    "g",
  ),
  new RegExp(String.raw`\.(?:has|includes|contains)\(\s*${IDENTITY_BRANCH_EXPRESSION}\s*\)`, "g"),
];

function genericExtensionSurfaceIdentityBranchFiles({ swift }) {
  const files = new Set([
    ...GENERIC_EXTENSION_SURFACE_IDENTITY_BRANCH_FULL_FILES,
    ...GENERIC_EXTENSION_SURFACE_IDENTITY_BRANCH_RANGES.map((range) => range.file),
  ]);

  return [...files].filter((file) => file.endsWith(".swift") === swift).sort();
}

function sourceRangesForGenericExtensionSurfaceIdentityBranches(source, file) {
  const ranges = [];
  if (GENERIC_EXTENSION_SURFACE_IDENTITY_BRANCH_FULL_FILES.has(file)) {
    ranges.push({ source, offset: 0 });
  }

  for (const range of GENERIC_EXTENSION_SURFACE_IDENTITY_BRANCH_RANGES) {
    if (range.file !== file) {
      continue;
    }

    const start = source.indexOf(range.startMarker);
    if (start < 0) {
      continue;
    }

    const end = source.indexOf(range.endMarker, start + range.startMarker.length);
    ranges.push({
      source: source.slice(start, end < 0 ? undefined : end),
      offset: start,
    });
  }

  return ranges;
}

function findGenericExtensionSurfaceIdentityBranchViolations(repoRoot, files, makeViolation) {
  const violations = [];

  for (const rawFile of files) {
    const file = normalizeRepoPath(rawFile);
    if (
      !GENERIC_EXTENSION_SURFACE_IDENTITY_BRANCH_FULL_FILES.has(file) &&
      !GENERIC_EXTENSION_SURFACE_IDENTITY_BRANCH_RANGES.some((range) => range.file === file)
    ) {
      continue;
    }

    const absolutePath = path.join(repoRoot, file);
    if (!existsSync(absolutePath)) {
      continue;
    }

    const rawSource = readFileSync(absolutePath, "utf8");
    const strippedSource = stripCommentsAndStrings(rawSource, { preserveStrings: true });
    const sourceRanges = sourceRangesForGenericExtensionSurfaceIdentityBranches(
      strippedSource,
      file,
    );

    for (const range of sourceRanges) {
      let found = false;
      for (const pattern of GENERIC_EXTENSION_IDENTITY_BRANCH_PATTERNS) {
        pattern.lastIndex = 0;
        const match = pattern.exec(range.source);
        if (!match) {
          continue;
        }

        const location = lineAndColumnForIndex(strippedSource, range.offset + match.index);
        violations.push(
          makeViolation({
            rule: "extension-surface-no-identity-branch",
            file,
            line: location.line,
            column: location.column,
            reason:
              "Generic extension-surface code must not branch on concrete tool, extension, status, widget, or display names.",
            remediation:
              "Add semantic protocol metadata at the producer boundary and route on that metadata instead of hardcoded identities.",
          }),
        );
        found = true;
        break;
      }

      if (found) {
        break;
      }
    }
  }

  return violations;
}

function makeIosViolation({ rule, file, line, column, reason, remediation }) {
  return {
    rule,
    file,
    line,
    column,
    reason,
    remediation,
    guide: IOS_ARCHITECTURE_GUIDE,
  };
}

function isAppleClientSwiftFile(filePath) {
  return (
    [...IOS_APP_SOURCE_ROOTS, APPLE_SHARED_CORE_ROOT].some((root) => filePath.startsWith(root)) &&
    filePath.endsWith(".swift")
  );
}

function collectIosSwiftFiles(repoRoot, files = undefined) {
  if (files) {
    return files.map(normalizeRepoPath).filter(isAppleClientSwiftFile).sort();
  }

  return [
    ...listFilesRecursively(path.join(repoRoot, "clients", "apple", "Oppi"), ".swift"),
    ...listFilesRecursively(path.join(repoRoot, "clients", "apple", "OppiDebugHarness"), ".swift"),
    ...listFilesRecursively(path.join(repoRoot, "clients", "apple", "OppiCore"), ".swift"),
  ]
    .map((absolutePath) => normalizeRepoPath(path.relative(repoRoot, absolutePath)))
    .sort();
}

function readSwiftSource(repoRoot, relativePath) {
  const absolutePath = path.join(repoRoot, relativePath);
  if (!existsSync(absolutePath)) {
    return null;
  }

  const source = readFileSync(absolutePath, "utf8");
  return {
    source,
    stripped: stripCommentsAndStrings(source),
  };
}

function findFirstMatch(source, regex) {
  regex.lastIndex = 0;
  const match = regex.exec(source);
  if (!match) {
    return null;
  }

  return {
    text: match[0],
    index: match.index,
  };
}

export function findIosLayerViolations(repoRoot, files = undefined) {
  const candidateFiles = collectIosSwiftFiles(repoRoot, files);
  const candidateSet = new Set(candidateFiles);
  const violations = [];

  for (const file of candidateFiles) {
    if (!IOS_APP_SOURCE_ROOTS.some((root) => file.startsWith(root))) {
      continue;
    }
    const parsed = readSwiftSource(repoRoot, file);
    if (!parsed) {
      continue;
    }
    const checks = [
      {
        rule: "ios-voice-lifecycle-owner",
        pattern: /\.\s*(?:stopRecording|cancelRecording)\s*\(/,
        allowed:
          !IOS_VOICE_LIFECYCLE_GUARDED_PREFIXES.some((prefix) => file.startsWith(prefix)) ||
          IOS_VOICE_LIFECYCLE_ALLOWED_FILES.has(file),
        reason:
          "Feature UI must not call stopRecording/cancelRecording on the voice manager directly.",
        remediation:
          "Route the lifecycle call through ComposerShared (for example cancelVoiceInputOnDismiss or handleKeyboardRestore).",
      },
      {
        rule: "ios-browser-system-open-owner",
        pattern: /\bUIApplication\s*\.\s*shared\s*\.\s*open\s*\(/,
        allowed: IOS_SYSTEM_URL_OPEN_ALLOWED_FILES.has(file),
        reason:
          "User-content web links must not bypass the browser preference with UIApplication.shared.open.",
        remediation:
          "Deliver an AppOpenRequest (.webLink or .system) to AppOpener through AppRootEnvironment.near(_:)?.opener or the root's openURL action; only AppOpener system-opens.",
      },
      {
        rule: "ios-browser-presentation-owner",
        pattern: /\bInAppBrowserPresenter\s*\.\s*present\s*\(/,
        allowed: IOS_IN_APP_BROWSER_ALLOWED_FILES.has(file),
        reason:
          "Only the browser preference owner and Tailnet authentication may present the in-app browser directly.",
        remediation:
          "Deliver AppOpenRequest.webLink to AppOpener so it applies the browser preference.",
      },
      {
        rule: "ios-open-unlock-owner",
        pattern: /\bperformWhenUnlocked\b/,
        allowed: IOS_UNLOCK_DEFERRAL_ALLOWED_FILES.has(file),
        reason: "Opens must wait for App Lock in one place.",
        remediation: "Call AppOpener.open; it waits for unlock, launch, and the target server.",
      },
      {
        rule: "timeline-text-link-interception",
        pattern:
          /\b(?:class|struct|extension)\s+[\w.]+(?:\s*<[^{}]*>)?\s*:\s*[^{}]*\bUITextViewDelegate\b/,
        allowed:
          !file.startsWith(IOS_TIMELINE_ROOT) ||
          /\bfunc\s+textView\s*\([^)]*\bprimaryActionFor\s+\w+\s*:\s*UITextItem\b/.test(
            parsed.stripped,
          ),
        reason:
          "Timeline UITextViewDelegate conformances must replace UIKit's default external link action.",
        remediation:
          "Implement textView(_:primaryActionFor:defaultAction:) in this file and deliver its AppOpenRequest with MarkdownLinkInteractionSupport.primaryAction(for:from:defaultAction:).",
      },
    ];
    for (const check of checks) {
      if (check.allowed) {
        continue;
      }
      const match = findFirstMatch(parsed.stripped, check.pattern);
      if (!match) {
        continue;
      }
      const location = lineAndColumnForIndex(parsed.stripped, match.index);
      violations.push(
        makeIosViolation({
          rule: check.rule,
          file,
          line: location.line,
          column: location.column,
          reason: check.reason,
          remediation: check.remediation,
        }),
      );
    }
  }

  for (const file of candidateFiles) {
    if (IOS_SESSION_STATUS_WRITER_ALLOWED_FILES.has(file)) {
      continue;
    }
    const parsed = readSwiftSource(repoRoot, file);
    if (!parsed) {
      continue;
    }
    for (const assignment of parsed.stripped.matchAll(IOS_SESSION_STATUS_ASSIGNMENT)) {
      const location = lineAndColumnForIndex(parsed.stripped, assignment.index);
      violations.push(
        makeIosViolation({
          rule: "ios-session-status-writer",
          file,
          line: location.line,
          column: location.column,
          reason: "Only SessionStore writes a session's status, from server snapshots.",
          remediation:
            "Let the server's state or session_summary carry the status. If this `status` is not a Session's, add the file to IOS_SESSION_STATUS_WRITER_ALLOWED_FILES.",
        }),
      );
    }
  }

  for (const file of candidateFiles) {
    if (!file.startsWith(APPLE_SHARED_CORE_ROOT)) {
      continue;
    }

    if (APPLE_SHARED_CORE_PLATFORM_ADAPTER_PREFIXES.some((prefix) => file.startsWith(prefix))) {
      continue;
    }

    const parsed = readSwiftSource(repoRoot, file);
    if (!parsed) {
      continue;
    }

    for (const framework of APPLE_SHARED_CORE_FORBIDDEN_IMPORTS) {
      const match = findFirstMatch(
        parsed.stripped,
        new RegExp(`^\\s*import\\s+${framework}\\b`, "m"),
      );
      if (!match) {
        continue;
      }

      const location = lineAndColumnForIndex(parsed.stripped, match.index);
      violations.push(
        makeIosViolation({
          rule: "apple-shared-core-platform-import",
          file,
          line: location.line,
          column: location.column,
          reason: `OppiCore non-adapter files must not import ${framework}.`,
          remediation:
            "Move UI, device, trust-delegate, notification, audio, or rendering code into OppiCore/PlatformAdapters/** or an app-specific adapter under Oppi/**.",
        }),
      );
    }
  }

  for (const { file, max } of IOS_CYCLOMATIC_DISABLE_BUDGETS) {
    if (!candidateSet.has(file) && files) {
      continue;
    }
    const parsed = readSwiftSource(repoRoot, file);
    if (!parsed) {
      violations.push(
        makeIosViolation({
          rule: "ios-cyclomatic-disable-budget",
          file,
          line: 1,
          column: 1,
          reason: "A budgeted timeline hot-path file is missing.",
          remediation:
            "Update IOS_CYCLOMATIC_DISABLE_BUDGETS in server/scripts/architecture-layer-rules.mjs for the moved or renamed file.",
        }),
      );
      continue;
    }
    const disables = parsed.source.split("cyclomatic_complexity").length - 1;
    if (disables > max) {
      violations.push(
        makeIosViolation({
          rule: "ios-cyclomatic-disable-budget",
          file,
          line: 1,
          column: 1,
          reason: `${file} has ${disables} cyclomatic_complexity disables (budget ${max}).`,
          remediation:
            "Split the function instead of disabling the complexity lint, or raise the budget deliberately in IOS_CYCLOMATIC_DISABLE_BUDGETS.",
        }),
      );
    }
  }

  // Release excludes the harness folder with EXCLUDED_SOURCE_FILE_NAMES patterns in project.yml.
  // Xcode's `*` does not cross `/`, so the patterns cover the folder and one level below it; a
  // deeper file (source or fixture) would ship in Release.
  const harnessFiles = files
    ? files.map(normalizeRepoPath).filter((file) => file.startsWith(IOS_DEBUG_HARNESS_ROOT))
    : listFilesRecursively(path.join(repoRoot, IOS_DEBUG_HARNESS_ROOT), "").map((absolutePath) =>
        normalizeRepoPath(path.relative(repoRoot, absolutePath)),
      );
  for (const file of harnessFiles.sort()) {
    if (file.slice(IOS_DEBUG_HARNESS_ROOT.length).split("/").length <= 2) {
      continue;
    }
    violations.push(
      makeIosViolation({
        rule: "ios-debug-harness-depth",
        file,
        line: 1,
        column: 1,
        reason:
          "Release excludes OppiDebugHarness/* and OppiDebugHarness/*/* only; a file nested deeper would compile or copy into the Release app.",
        remediation:
          "Keep harness files at most one folder below OppiDebugHarness, or add a matching EXCLUDED_SOURCE_FILE_NAMES pattern to the Oppi target's Release settings in project.yml.",
      }),
    );
  }

  // Pool builds use a shared compilation cache with prefix mapping, which compiles #filePath
  // to /^src/...; a test that opens a file through it finds nothing.
  const testFiles = files
    ? files
        .map(normalizeRepoPath)
        .filter(
          (file) =>
            IOS_TEST_TARGET_ROOTS.some((root) => file.startsWith(root)) && file.endsWith(".swift"),
        )
    : IOS_TEST_TARGET_ROOTS.flatMap((root) =>
        listFilesRecursively(path.join(repoRoot, root), ".swift").map((absolutePath) =>
          normalizeRepoPath(path.relative(repoRoot, absolutePath)),
        ),
      );
  for (const file of testFiles.sort()) {
    const parsed = readSwiftSource(repoRoot, file);
    const match = parsed && findTestSourcePathUse(parsed.stripped);
    if (!match) {
      continue;
    }
    const location = lineAndColumnForIndex(parsed.stripped, match.index);
    violations.push(
      makeIosViolation({
        rule: "ios-test-no-source-paths",
        file,
        line: location.line,
        column: location.column,
        reason:
          "Tests use #filePath/#file only as a failure-location default argument; pool builds compile it to a mapped /^src path, so a path built from it opens nothing.",
        remediation:
          "Load the file from the test bundle (add it as a resource of the test target; see TestFixtures/ProtocolFixtures in OppiTests).",
      }),
    );
  }

  if (!files || candidateSet.has(IOS_SPEECH_CONTEXT_ORDER.file)) {
    const parsed = readSwiftSource(repoRoot, IOS_SPEECH_CONTEXT_ORDER.file);
    const startIndex = parsed?.stripped.indexOf(IOS_SPEECH_CONTEXT_ORDER.sliceStart) ?? -1;
    const endIndex =
      startIndex < 0 ? -1 : parsed.stripped.indexOf(IOS_SPEECH_CONTEXT_ORDER.sliceEnd, startIndex);
    const body = endIndex < 0 ? null : parsed.stripped.slice(startIndex, endIndex);
    const setContextAt = body?.indexOf("setContext(") ?? -1;
    const analysisStartAt = body?.indexOf("start(inputSequence:") ?? -1;
    if (setContextAt < 0 || analysisStartAt < 0 || setContextAt > analysisStartAt) {
      violations.push(
        makeIosViolation({
          rule: "ios-speech-context-before-start",
          file: IOS_SPEECH_CONTEXT_ORDER.file,
          line: 1,
          column: 1,
          reason:
            "The on-device dictation session must call SpeechAnalyzer.setContext before start(inputSequence:), or the hint phrases are not used.",
          remediation:
            "Keep setContext ahead of start(inputSequence:) inside AppleOnDeviceVoiceProvider's start(); if the function was renamed, update IOS_SPEECH_CONTEXT_ORDER.",
        }),
      );
    }
  }

  for (const runtimeFile of IOS_RUNTIME_UI_FREE_FILES) {
    if (!candidateSet.has(runtimeFile)) {
      continue;
    }

    const parsed = readSwiftSource(repoRoot, runtimeFile);
    if (!parsed) {
      continue;
    }

    const match = findFirstMatch(parsed.stripped, /^\s*import\s+UIKit\b/m);
    if (!match) {
      continue;
    }

    const location = lineAndColumnForIndex(parsed.stripped, match.index);
    violations.push(
      makeIosViolation({
        rule: "runtime-no-uikit",
        file: runtimeFile,
        line: location.line,
        column: location.column,
        reason: "Runtime reducer/coalescer files must remain UIKit-free.",
        remediation:
          "Move UIKit logic into Features/Chat/Timeline host views; keep runtime reducers on Foundation-only dependencies.",
      }),
    );
  }

  for (const file of candidateFiles) {
    if (!IOS_VIEW_LAYER_PATH_PREFIXES.some((prefix) => file.startsWith(prefix))) {
      continue;
    }

    const parsed = readSwiftSource(repoRoot, file);
    if (!parsed) {
      continue;
    }

    for (const forbiddenType of IOS_FORBIDDEN_VIEW_NETWORK_TYPES) {
      const match = findFirstMatch(parsed.stripped, new RegExp(`\\b${forbiddenType}\\b`));
      if (!match) {
        continue;
      }

      const location = lineAndColumnForIndex(parsed.stripped, match.index);
      violations.push(
        makeIosViolation({
          rule: "view-layer-network-boundary",
          file,
          line: location.line,
          column: location.column,
          reason: `View-layer files must not reference ${forbiddenType} directly.`,
          remediation:
            "Route network operations through stores/session managers and keep view files focused on rendering + user intent.",
        }),
      );
    }
  }

  for (const file of candidateFiles) {
    if (!IOS_VIEW_LAYER_PATH_PREFIXES.some((prefix) => file.startsWith(prefix))) {
      continue;
    }

    const parsed = readSwiftSource(repoRoot, file);
    if (!parsed) {
      continue;
    }

    for (const { label, pattern } of IOS_FORBIDDEN_VIEW_CONNECTION_ACCESS) {
      const match = findFirstMatch(parsed.stripped, pattern);
      if (!match) {
        continue;
      }

      const location = lineAndColumnForIndex(parsed.stripped, match.index);
      violations.push(
        makeIosViolation({
          rule: "view-layer-connection-boundary",
          file,
          line: location.line,
          column: location.column,
          reason: `View-layer files must not reference ${label}; the connection and its shared stores stay outside them.`,
          remediation:
            "Take explicit values (SessionContentAccess, MarkdownResourceAccess, icon cache) and typed actions from chat composition instead of reading app services in the view layer.",
        }),
      );
    }
  }

  for (const file of candidateFiles) {
    if (
      !IOS_COLD_LIST_PROJECTION_CONSUMER_PATH_PREFIXES.some((prefix) => file.startsWith(prefix))
    ) {
      continue;
    }

    const parsed = readSwiftSource(repoRoot, file);
    if (!parsed) {
      continue;
    }

    const match = findFirstMatch(parsed.stripped, /\bsessionStore\s*(?:[?!]\s*)?\.\s*sessions\b/);
    if (!match) {
      continue;
    }

    const location = lineAndColumnForIndex(parsed.stripped, match.index);
    violations.push(
      makeIosViolation({
        rule: "list-projection-consumer",
        file,
        line: location.line,
        column: location.column,
        reason: "Workspace and quick-session list views must not read full SessionStore.sessions.",
        remediation:
          "Read SessionStore.listProjectionSessions or listProjectionSessions(workspaceId:) so hot full-session changes do not rebuild list UI.",
      }),
    );
  }

  const isolatedStoreNames = IOS_ISOLATED_STORES.map((store) => store.typeName);
  for (const store of IOS_ISOLATED_STORES) {
    if (!candidateSet.has(store.file)) {
      continue;
    }

    const parsed = readSwiftSource(repoRoot, store.file);
    if (!parsed) {
      continue;
    }

    const disallowedStoreNames = isolatedStoreNames.filter((name) => name !== store.typeName);

    for (const disallowedStoreName of disallowedStoreNames) {
      const match = findFirstMatch(parsed.stripped, new RegExp(`\\b${disallowedStoreName}\\b`));
      if (!match) {
        continue;
      }

      const location = lineAndColumnForIndex(parsed.stripped, match.index);
      violations.push(
        makeIosViolation({
          rule: "store-isolation",
          file: store.file,
          line: location.line,
          column: location.column,
          reason: `${store.typeName} must not depend on ${disallowedStoreName}.`,
          remediation:
            "Keep stores isolated. Move shared behavior into helpers/services and coordinate cross-store workflows in ServerConnection.",
        }),
      );
    }
  }

  const genericExtensionFiles = files
    ? files.map(normalizeRepoPath)
    : genericExtensionSurfaceIdentityBranchFiles({ swift: true });
  violations.push(
    ...findGenericExtensionSurfaceIdentityBranchViolations(
      repoRoot,
      genericExtensionFiles,
      makeIosViolation,
    ),
  );

  return sortArchitectureViolations(violations);
}

// ─── Push relay ───

export const RELAY_ARCHITECTURE_GUIDE = "protocol/push/spec.md#6-threat-model";

/** Packages that could open an envelope. The relay must never carry decryption code. */
const RELAY_FORBIDDEN_PACKAGE = /(hpke|ml-?kem|x-?wing|post-quantum|noble)/i;

function makeRelayViolation({ rule, file, line, column, reason, remediation, target }) {
  return {
    rule,
    file,
    importer: file,
    target,
    line,
    column,
    reason,
    remediation,
    guide: RELAY_ARCHITECTURE_GUIDE,
  };
}

/**
 * relay/ stands alone and cannot decrypt: it imports nothing from server/ or clients/, no
 * HPKE or KEM package, and never calls `subtle.decrypt`.
 */
export function findRelayLayerViolations(repoRoot, files = undefined) {
  const candidateFiles = (
    files ??
    ["src", "tests"].flatMap((dir) =>
      listFilesRecursively(path.join(repoRoot, "relay", dir), ".ts").map((absolutePath) =>
        normalizeRepoPath(path.relative(repoRoot, absolutePath)),
      ),
    )
  ).filter((file) => file.startsWith("relay/") && file.endsWith(".ts"));

  const violations = [];
  for (const file of candidateFiles) {
    const absolutePath = path.join(repoRoot, file);
    for (const entry of readImportEntriesFromFile(absolutePath)) {
      const target = resolveRelativeModule(repoRoot, file, entry.specifier);
      if (target !== null && !target.startsWith("relay/")) {
        violations.push(
          makeRelayViolation({
            rule: "relay-standalone",
            file,
            target,
            line: entry.line,
            column: entry.column,
            reason: "relay/ must not import code outside relay/.",
            remediation: "Keep the relay self-contained; duplicate the small piece it needs.",
          }),
        );
      }
      if (target === null && RELAY_FORBIDDEN_PACKAGE.test(entry.specifier)) {
        violations.push(
          makeRelayViolation({
            rule: "relay-no-decryption",
            file,
            target: entry.specifier,
            line: entry.line,
            column: entry.column,
            reason: "relay/ must not depend on an HPKE or KEM library.",
            remediation: "The relay checks envelope size and version only; it never opens one.",
          }),
        );
      }
    }
    const source = readFileSync(absolutePath, "utf8");
    const decrypt = /\bsubtle\s*\.\s*decrypt\b|\bcreateDecipheriv\b/.exec(source);
    if (decrypt) {
      const { line, column } = lineAndColumnForIndex(source, decrypt.index);
      violations.push(
        makeRelayViolation({
          rule: "relay-no-decryption",
          file,
          target: decrypt[0],
          line,
          column,
          reason: "relay/ must contain no decryption code.",
          remediation: "The relay checks envelope size and version only; it never opens one.",
        }),
      );
    }
  }
  return sortArchitectureViolations(violations);
}
