import { spawnSync } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { describe, expect, it } from "vitest";

import {
  findFileLineBudgetViolations,
  findIosLayerViolations,
  findServerLayerViolations,
  findServerPluginImportViolations,
  findSharedPackageViolations,
} from "../scripts/architecture-layer-rules.mjs";

function write(path: string, content: string): void {
  mkdirSync(join(path, ".."), { recursive: true });
  writeFileSync(path, content);
}

// A file of exactly `count` lines, trailing newline included.
function sourceLines(count: number): string {
  return "let value = 0\n".repeat(count);
}

function writeLineBudgetBaseline(
  repoRoot: string,
  files: Record<string, { budget: number; reason: string; owner: string }>,
): void {
  write(
    join(repoRoot, "scripts/file-line-budget-baseline.json"),
    JSON.stringify({ files }, null, 2),
  );
}

describe("architecture layer rule helpers", () => {
  it("restricts system URL opens to the iOS open owner", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-browser-open-"));
    try {
      const forbidden = [
        "clients/apple/Oppi/App/OppiApp.swift",
        "clients/apple/Oppi/Features/FileBrowser/HTMLPreviewView.swift",
        "clients/apple/Oppi/Features/Chat/Support/ExtensionNativeBlockViews.swift",
        "clients/apple/Oppi/Features/Chat/Timeline/Assistant/AssistantMarkdownContentView.swift",
        "clients/apple/Oppi/Features/Chat/Timeline/Rows/ThinkingTimelineRowContent.swift",
      ];
      const allowed = [
        "clients/apple/Oppi/App/AppOpener.swift",
        "clients/apple/OppiTests/BrowserTests.swift",
      ];
      for (const file of [...forbidden, ...allowed]) {
        write(
          join(repoRoot, file),
          "func open(_ url: URL) { UIApplication\n .shared .open (url) }\n",
        );
      }
      write(
        join(repoRoot, "clients/apple/Oppi/CommentOnly.swift"),
        [
          "// UIApplication.shared.open(url)",
          'let note = "UIApplication.shared.open(url)"',
          "/* UIApplication.shared.open(url) */",
        ].join("\n"),
      );
      const violations = findIosLayerViolations(repoRoot).filter(
        (v) => v.rule === "ios-browser-system-open-owner",
      );
      expect(violations.map((v) => v.file).sort()).toEqual(forbidden.sort());
      expect(violations.every((v) => v.line === 1)).toBe(true);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("allows direct in-app browser presentation only at the open owner and Tailnet auth", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-browser-present-"));
    try {
      const forbidden = [
        "clients/apple/Oppi/App/OppiApp.swift",
        "clients/apple/Oppi/Features/FileBrowser/HTMLPreviewView.swift",
      ];
      for (const file of [
        ...forbidden,
        "clients/apple/Oppi/App/AppOpener.swift",
        "clients/apple/Oppi/Features/Settings/TailnetSettingsViewController.swift",
      ]) {
        write(
          join(repoRoot, file),
          "func open(_ url: URL) { InAppBrowserPresenter .present (url: url) }\n",
        );
      }
      write(
        join(repoRoot, "clients/apple/Oppi/CommentOnly.swift"),
        [
          "// InAppBrowserPresenter.present(url: url)",
          'let note = "InAppBrowserPresenter.present(url: url)"',
        ].join("\n"),
      );
      const violations = findIosLayerViolations(repoRoot).filter(
        (v) => v.rule === "ios-browser-presentation-owner",
      );
      expect(violations.map((v) => v.file).sort()).toEqual(forbidden.sort());
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("requires a same-file primary link action for timeline text-view delegates", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-text-links-"));
    try {
      const timeline = "clients/apple/Oppi/Features/Chat/Timeline/";
      write(
        join(repoRoot, timeline, "Missing.swift"),
        [
          "class Missing: UIView,\n UITextViewDelegate {}",
          "// func textView(_ v: UITextView, primaryActionFor item: UITextItem, defaultAction: UIAction) {}",
          'let note = "primaryActionFor item: UITextItem"',
        ].join("\n"),
      );
      write(
        join(repoRoot, timeline, "ExtensionMissing.swift"),
        "extension Row: UITextViewDelegate {}\n",
      );
      write(
        join(repoRoot, timeline, "GenericMissing.swift"),
        "final class GenericMissing<Content>: UIView, UITextViewDelegate {}\n",
      );
      write(
        join(repoRoot, timeline, "NestedMissing.swift"),
        "extension Namespace.Row: UITextViewDelegate {}\n",
      );
      write(
        join(repoRoot, timeline, "Intercepted.swift"),
        [
          "class Intercepted: UIView {}",
          "extension Intercepted: UITextViewDelegate {",
          "  func textView(_ view: UITextView,\n primaryActionFor item: UITextItem, defaultAction: UIAction) -> UIAction? {",
          "    MarkdownLinkInteractionSupport.primaryAction(for: .webLink(url), defaultAction: defaultAction)",
          "  }",
          "}",
        ].join("\n"),
      );
      write(join(repoRoot, timeline, "NoDelegate.swift"), "class NoDelegate: UIView {}\n");
      write(
        join(repoRoot, "clients/apple/Oppi/Core/Views/OutsideTimeline.swift"),
        "class Reader: UIView, UITextViewDelegate {}\n",
      );
      const violations = findIosLayerViolations(repoRoot).filter(
        (v) => v.rule === "timeline-text-link-interception",
      );
      expect(violations.map((v) => v.file).sort()).toEqual([
        `${timeline}ExtensionMissing.swift`,
        `${timeline}GenericMissing.swift`,
        `${timeline}Missing.swift`,
        `${timeline}NestedMissing.swift`,
      ]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags server tests placed under src", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-src-tests-"));

    try {
      write(join(repoRoot, "server/src/leaked.test.ts"), "import { describe } from 'vitest';\n");

      const violations = findServerLayerViolations(repoRoot);
      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "server-test-placement",
            file: "server/src/leaked.test.ts",
            target: "server/tests/**",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags types.ts imports as protocol leaf violations", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-server-"));

    try {
      write(join(repoRoot, "server/src/types.ts"), 'import type { X } from "./foo.js";\n');
      write(join(repoRoot, "server/src/foo.ts"), "export interface X { value: string; }\n");

      const violations = findServerLayerViolations(repoRoot);
      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "types-protocol-leaf",
            importer: "server/src/types.ts",
            target: "./foo.js",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags iOS runtime UIKit imports and view direct APIClient use", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-ios-"));

    try {
      write(
        join(repoRoot, "clients/apple/OppiCore/Runtime/TimelineReducer.swift"),
        "import UIKit\n",
      );
      write(
        join(repoRoot, "clients/apple/OppiCore/Runtime/DeltaCoalescer.swift"),
        "import Foundation\n",
      );

      write(
        join(repoRoot, "clients/apple/Oppi/Core/Views/BadView.swift"),
        ["import Foundation", "struct BadView {", "  let client = APIClient()", "}"].join("\n"),
      );

      write(
        join(repoRoot, "clients/apple/Oppi/Core/Services/SessionStore.swift"),
        "import Foundation\n",
      );
      write(
        join(repoRoot, "clients/apple/Oppi/Core/Services/WorkspaceStore.swift"),
        "import Foundation\n",
      );
      write(
        join(repoRoot, "clients/apple/OppiCore/Stores/AskRequestStore.swift"),
        "import Foundation\n",
      );
      write(
        join(repoRoot, "clients/apple/OppiCore/Stores/MessageQueueStore.swift"),
        "import Foundation\n",
      );
      write(
        join(repoRoot, "clients/apple/OppiCore/Stores/ReviewCommentStore.swift"),
        "import Foundation\n",
      );
      write(
        join(repoRoot, "clients/apple/OppiCore/Stores/FileIndexStore.swift"),
        "import Foundation\n",
      );
      write(
        join(repoRoot, "clients/apple/OppiCore/Stores/GitStatusStore.swift"),
        "import Foundation\n",
      );

      const violations = findIosLayerViolations(repoRoot);

      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "runtime-no-uikit",
            file: "clients/apple/OppiCore/Runtime/TimelineReducer.swift",
          }),
          expect.objectContaining({
            rule: "view-layer-network-boundary",
            file: "clients/apple/Oppi/Core/Views/BadView.swift",
          }),
        ]),
      );

      const storeIsolationViolations = violations.filter(
        (violation) => violation.rule === "store-isolation",
      );
      expect(storeIsolationViolations).toHaveLength(0);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags view-layer files that hold the connection or reach transport through it", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-ios-connection-"));

    try {
      const cases: Array<[string, string]> = [
        [
          "clients/apple/Oppi/Features/Chat/Timeline/HoldsConnection.swift",
          "struct HoldsConnection { let connection: ServerConnection }",
        ],
        [
          "clients/apple/Oppi/Features/Chat/Timeline/ReadsApiClient.swift",
          "func fetch(_ c: Owner) { _ = c.apiClient }",
        ],
        [
          "clients/apple/Oppi/Features/Chat/Timeline/WritesEnvironment.swift",
          "func host(_ v: V) -> some View { v.environment(\\.apiClient, nil) }",
        ],
        [
          "clients/apple/Oppi/Features/Chat/Timeline/ReadsWsClient.swift",
          "func stream(_ c: Owner) { _ = c.wsClient }",
        ],
        [
          "clients/apple/Oppi/Features/Chat/Timeline/ReadsStore.swift",
          'func lookup(_ c: Owner) { _ = c.sessionStore.session(id: "s") }',
        ],
        [
          "clients/apple/Oppi/Features/Chat/Timeline/HoldsWorkspaceStore.swift",
          "struct HoldsWorkspaceStore { let store: WorkspaceStore }",
        ],
        [
          "clients/apple/Oppi/Core/Views/CoreViewConnection.swift",
          "struct CoreViewConnection { let coordinator: ConnectionCoordinator }",
        ],
      ];
      for (const [file, source] of cases) {
        write(join(repoRoot, file), `import Foundation\n${source}\n`);
      }
      write(
        join(repoRoot, "clients/apple/Oppi/Features/Chat/Timeline/Clean.swift"),
        [
          "import Foundation",
          "// ServerConnection and .apiClient in comments do not count.",
          'let note = "ServerConnection apiClient sessionStore"',
          "struct Clean { let sessionContent: SessionContentAccess; let manager: ChatSessionManager }",
        ].join("\n"),
      );
      write(
        join(repoRoot, "clients/apple/Oppi/Features/Chat/ChatComposition.swift"),
        "struct ChatComposition { let connection: ServerConnection; let store: SessionStore }\n",
      );

      const violations = findIosLayerViolations(repoRoot).filter(
        (violation) => violation.rule === "view-layer-connection-boundary",
      );

      expect(violations.map((violation) => violation.file).sort()).toEqual(
        cases.map(([file]) => file).sort(),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags platform imports in non-adapter shared Apple core files", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-apple-core-"));

    try {
      write(
        join(repoRoot, "clients/apple/OppiCore/Models/BadDTO.swift"),
        ["import Foundation", "import SwiftUI", "struct BadDTO {}"].join("\n"),
      );
      write(
        join(repoRoot, "clients/apple/OppiCore/PlatformAdapters/MacImageAdapter.swift"),
        ["import AppKit", "struct MacImageAdapter {}"].join("\n"),
      );

      const violations = findIosLayerViolations(repoRoot);

      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "apple-shared-core-platform-import",
            file: "clients/apple/OppiCore/Models/BadDTO.swift",
          }),
        ]),
      );
      expect(violations).not.toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "apple-shared-core-platform-import",
            file: "clients/apple/OppiCore/PlatformAdapters/MacImageAdapter.swift",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags workspace and quick-session views that read full session lists", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-ios-list-projection-"));

    try {
      write(
        join(repoRoot, "clients/apple/Oppi/Features/Workspaces/BadWorkspaceView.swift"),
        [
          "import SwiftUI",
          "struct BadWorkspaceView: View {",
          "  @Environment(SessionStore.self) private var sessionStore",
          "  var body: some View { Text(String(sessionStore.sessions.count)) }",
          "}",
        ].join("\n"),
      );

      write(
        join(repoRoot, "clients/apple/Oppi/Features/QuickSession/BadQuickSessionView.swift"),
        [
          "import SwiftUI",
          "struct BadQuickSessionView: View {",
          "  let conn: ServerConnection",
          "  var body: some View { Text(String(conn.sessionStore.sessions.count)) }",
          "}",
        ].join("\n"),
      );

      const violations = findIosLayerViolations(repoRoot);

      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "list-projection-consumer",
            file: "clients/apple/Oppi/Features/Workspaces/BadWorkspaceView.swift",
          }),
          expect.objectContaining({
            rule: "list-projection-consumer",
            file: "clients/apple/Oppi/Features/QuickSession/BadQuickSessionView.swift",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags every Pi AI compat import", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-pi-ai-compat-"));

    try {
      write(
        join(repoRoot, "server/src/random-title-helper.ts"),
        'import { completeSimple } from "@earendil-works/pi-ai/compat";\nexport { completeSimple };\n',
      );
      write(
        join(repoRoot, "server/src/pi-model-auth-service.ts"),
        'import { getModel } from "@earendil-works/pi-ai/compat";\nexport { getModel };\n',
      );
      write(
        join(repoRoot, "server/src/dynamic-model-helper.ts"),
        'export async function loadCompat() { return import("@earendil-works/pi-ai/compat", {}); }\n',
      );

      const violations = findServerLayerViolations(repoRoot);

      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "pi-ai-compat-boundary",
            file: "server/src/random-title-helper.ts",
            target: "@earendil-works/pi-ai/compat",
          }),
          expect.objectContaining({
            rule: "pi-ai-compat-boundary",
            file: "server/src/dynamic-model-helper.ts",
            target: "@earendil-works/pi-ai/compat",
          }),
        ]),
      );
      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "pi-ai-compat-boundary",
            file: "server/src/pi-model-auth-service.ts",
            target: "@earendil-works/pi-ai/compat",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags route modules importing other concrete route modules", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-route-import-"));

    try {
      write(
        join(repoRoot, "server/src/routes/sessions.ts"),
        'import { createWorkspaceRoutes } from "./workspaces.js";\nexport { createWorkspaceRoutes };\n',
      );
      write(
        join(repoRoot, "server/src/routes/workspaces.ts"),
        "export function createWorkspaceRoutes(): void {}\n",
      );
      write(
        join(repoRoot, "server/src/routes/index.ts"),
        'import { createWorkspaceRoutes } from "./workspaces.js";\nexport { createWorkspaceRoutes };\n',
      );

      const violations = findServerLayerViolations(repoRoot);

      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "route-to-route-boundary",
            file: "server/src/routes/sessions.ts",
            target: "server/src/routes/workspaces.ts",
          }),
        ]),
      );
      expect(violations).not.toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "route-to-route-boundary",
            file: "server/src/routes/index.ts",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags direct DB/storage imports in CLI app-state API clients", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-cli-api-first-"));

    try {
      write(
        join(repoRoot, "server/src/cli/commands/workspace.ts"),
        'import type { Storage } from "../../storage.js";\nexport type WorkspaceStorage = Storage;\n',
      );
      write(join(repoRoot, "server/src/storage.ts"), "export class Storage {}\n");

      const violations = findServerLayerViolations(repoRoot);

      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "cli-app-state-api-first",
            file: "server/src/cli/commands/workspace.ts",
            target: "server/src/storage.ts",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags mirror resume imports outside lifecycle/open policy modules", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-mirror-resume-"));

    try {
      write(
        join(repoRoot, "server/src/random-open-helper.ts"),
        'import { canPromoteMirrorSession } from "./mirror-session-resume.js";\nexport { canPromoteMirrorSession };\n',
      );
      write(
        join(repoRoot, "server/src/session-lifecycle-service.ts"),
        'import { canPromoteMirrorSession } from "./mirror-session-resume.js";\nexport { canPromoteMirrorSession };\n',
      );
      write(
        join(repoRoot, "server/src/mirror-session-resume.ts"),
        "export function canPromoteMirrorSession(): boolean { return true; }\n",
      );

      const violations = findServerLayerViolations(repoRoot);

      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "mirror-resume-boundary",
            file: "server/src/random-open-helper.ts",
            target: "server/src/mirror-session-resume.ts",
          }),
        ]),
      );
      expect(violations).not.toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "mirror-resume-boundary",
            file: "server/src/session-lifecycle-service.ts",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags updateConfig calls outside storage and settings, and ignores comments", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-config-update-"));

    try {
      const call =
        "export const save = (foo: { updateConfig(u: object): void }) => foo.updateConfig({});\n";
      write(join(repoRoot, "server/src/routes/x.ts"), call);
      write(join(repoRoot, "server/src/storage/x.ts"), call);
      write(join(repoRoot, "server/src/settings/x.ts"), call);
      write(
        join(repoRoot, "server/src/commented.ts"),
        "// foo.updateConfig({}) was removed\n/* foo.updateConfig({}) */\nexport const ok = 1;\n",
      );

      const flagged = findServerLayerViolations(repoRoot)
        .filter((violation) => violation.rule === "config-update-boundary")
        .map((violation) => violation.file);

      expect(flagged).toEqual(["server/src/routes/x.ts"]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags code that locates Pi's package outside pi-private.ts", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-pi-private-"));

    try {
      const locate =
        'export const dist = import.meta.resolve("@earendil-works/pi-coding-agent");\n';
      write(join(repoRoot, "server/src/pi-private.ts"), locate);
      write(join(repoRoot, "server/src/share.ts"), locate);
      write(
        join(repoRoot, "server/src/commented.ts"),
        '// import.meta.resolve("@earendil-works/pi-coding-agent")\nexport const ok = 1;\n',
      );

      const flagged = findServerLayerViolations(repoRoot)
        .filter((violation) => violation.rule === "pi-private-boundary")
        .map((violation) => violation.file);

      expect(flagged).toEqual(["server/src/share.ts"]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("holds a plugin's server.ts to oppi/v1, Node, its own files, and other plugins' contracts, and its other code off the server's source", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-plugin-facet-"));
    const facet = "server/plugins/demo/server.ts";
    try {
      write(
        join(repoRoot, facet),
        [
          'import { definePlugin } from "oppi/v1";',
          'import { obj } from "oppi/v1/schema";',
          'import { join } from "node:path";',
          'import { listPage } from "./pages.js";',
          'import { row } from "./ui/row.js";',
          'import { DurableJobs } from "../background-jobs/contract.js";',
          'import type { ScreenPage } from "../../src/types/screens.js";',
          'import { Harness } from "@earendil-works/pi-durable";',
          'import WebSocket from "ws";',
          'import { subagentsView } from "../subagents/view.js";',
          'import { escape } from "./../demo/../../src/escape.js";',
          'export { helper } from "../../src/helper.js";',
        ].join("\n"),
      );
      // The plugin's other files reach the server through oppi/v1 too; its tests may not.
      write(
        join(repoRoot, "server/plugins/demo/pages.ts"),
        [
          'import type { ScreenPage } from "oppi/v1";',
          'import type { McpExposure } from "../../src/types/mcp.js";',
          'import { row } from "./ui/row.js";',
        ].join("\n"),
      );
      write(
        join(repoRoot, "server/plugins/demo/demo.test.ts"),
        'import { normalize } from "../../src/extension-ui-contract.ts";\n',
      );
      const violations = findServerPluginImportViolations(repoRoot);
      expect(violations.map((v) => [v.file, v.line, v.target, v.rule])).toEqual([
        ["server/plugins/demo/pages.ts", 2, "../../src/types/mcp.js", "plugin-server-imports"],
        [facet, 7, "../../src/types/screens.js", "plugin-facet-imports"],
        [facet, 8, "@earendil-works/pi-durable", "plugin-facet-imports"],
        [facet, 9, "ws", "plugin-facet-imports"],
        [facet, 10, "../subagents/view.js", "plugin-facet-imports"],
        [facet, 11, "./../demo/../../src/escape.js", "plugin-facet-imports"],
        [facet, 12, "../../src/helper.js", "plugin-facet-imports"],
      ]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("holds the shared package to itself, Node and its listed packages, types included", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-shared-"));
    try {
      write(
        join(repoRoot, "server/src/shared/package.json"),
        JSON.stringify({ peerDependencies: { "@earendil-works/pi-ai": "*" } }),
      );
      write(
        join(repoRoot, "server/src/shared/push/sender.ts"),
        [
          'import { createHash } from "node:crypto";',
          'import type { Message } from "@earendil-works/pi-ai/types";',
          'import { generateId } from "../id.js";',
          'import { createLogger } from "../../logger.js";',
          'import type { Storage } from "../../storage.js";',
          'export type Config = import("../../types/config.js").ServerConfig;',
          'import WebSocket from "ws";',
          'import { sentBy } from "../../../plugins/subagents/reporter.js";',
        ].join("\n"),
      );
      expect(
        findSharedPackageViolations(repoRoot).map((v) => [v.rule, v.line, v.target]),
      ).toEqual([
        ["shared-standalone", 4, "server/src/logger.js"],
        ["shared-standalone", 5, "server/src/storage.js"],
        ["shared-standalone", 6, "server/src/types/config.js"],
        ["shared-standalone", 7, "ws"],
        ["shared-standalone", 8, "server/plugins/subagents/reporter.js"],
      ]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("lets the Pi Roam plugins take only the shared package from the server's source", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-roam-"));
    try {
      write(
        join(repoRoot, "pi-extensions/oppi-roam/core/entry.ts"),
        [
          'export { PushSender } from "../../../server/src/shared/push/push-sender.ts";',
          'export { createLogger } from "../../../server/src/logger.ts";',
          'export type Config = import("../../../server/src/types/config.ts").ServerConfig;',
          'export { SubagentReporter } from "../../../server/plugins/subagents/reporter.ts";',
        ].join("\n"),
      );
      // The bundle built from entry.ts is not a source; a hand-written .js file is.
      const plain = 'export { createLogger } from "../../../server/src/logger.js";\n';
      write(join(repoRoot, "pi-extensions/oppi-roam/core/oppi.js"), plain);
      write(join(repoRoot, "pi-extensions/oppi-roam/phone/log.js"), plain);
      write(join(repoRoot, "pi-extensions/oppi-usage/core/oppi.js"), plain);
      write(join(repoRoot, "pi-extensions/oppi-usage/readers/log.ts"), plain);
      expect(
        findSharedPackageViolations(repoRoot).map((v) => [v.rule, v.line, v.target]),
      ).toEqual([
        ["roam-shared-only", 2, "server/src/logger.ts"],
        ["roam-shared-only", 3, "server/src/types/config.ts"],
        ["roam-shared-only", 4, "server/plugins/subagents/reporter.ts"],
        ["roam-shared-only", 1, "server/src/logger.js"],
        ["roam-shared-only", 1, "server/src/logger.js"],
      ]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("refuses the shared package to built-in plugins and CLI commands, but for subagents' agent-message", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-shared-plugins-"));
    try {
      const imports = [
        'import { sentBy } from "../../src/shared/agent-message.js";',
        'import { PushSender } from "../../src/shared/push/push-sender.js";',
      ].join("\n");
      for (const file of ["demo/server.ts", "demo/pages.ts", "subagents/server.ts", "subagents/reporter.ts"]) {
        write(join(repoRoot, "server/plugins", file), imports);
      }
      expect(
        findServerPluginImportViolations(repoRoot).map((v) => [v.file, v.line, v.rule]),
      ).toEqual([
        ["server/plugins/demo/pages.ts", 1, "plugin-server-imports"],
        ["server/plugins/demo/pages.ts", 2, "plugin-server-imports"],
        ["server/plugins/demo/server.ts", 1, "plugin-facet-imports"],
        ["server/plugins/demo/server.ts", 2, "plugin-facet-imports"],
        ["server/plugins/subagents/reporter.ts", 2, "plugin-server-imports"],
        ["server/plugins/subagents/server.ts", 2, "plugin-facet-imports"],
      ]);

      write(
        join(repoRoot, "server/src/cli/commands/devices.ts"),
        'import { DeviceAuthStore } from "../../shared/storage/device-auth.js";\nexport { DeviceAuthStore };\n',
      );
      expect(findServerLayerViolations(repoRoot).map((v) => v.rule)).toEqual([
        "cli-app-state-api-first",
      ]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags a session status assignment outside the lifecycle owner", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-status-writer-"));

    try {
      const assignment =
        'export const end = (s: { status: string }) => { s.status = "stopped"; };\n';
      write(join(repoRoot, "server/src/session-random.ts"), assignment);
      write(
        join(repoRoot, "server/src/session-bracket.ts"),
        'export const end = (s: { status?: string }) => { s["status"] = "stopped"; s.status ??= "ready"; };\n',
      );
      write(join(repoRoot, "server/src/session-lifecycle-state.ts"), assignment);
      write(
        join(repoRoot, "server/src/session-reader.ts"),
        [
          'export const busy = (s: { status: string }) => s.status === "busy" || s.status !== "ready";',
          'const created = { status: "ready" };',
          '// s.status = "stopped" was removed',
          "",
        ].join("\n"),
      );

      const flagged = findServerLayerViolations(repoRoot)
        .filter((violation) => violation.rule === "session-status-writer")
        .map((violation) => violation.file);

      expect(flagged.sort()).toEqual([
        "server/src/session-bracket.ts",
        "server/src/session-bracket.ts",
        "server/src/session-random.ts",
      ]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags a client session status assignment outside SessionStore", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-ios-status-writer-"));

    try {
      const assignment = "func end(_ s: inout Session) { s.status = .stopped }\n";
      const router = "clients/apple/Oppi/Core/Networking/Router.swift";
      const manager = "clients/apple/OppiCore/Runtime/Manager.swift";
      write(join(repoRoot, router), assignment);
      write(
        join(repoRoot, manager),
        "func copy(_ a: inout Session, _ b: Session) { a.status=b.status; list[0] .status = .busy }\n",
      );
      write(join(repoRoot, "clients/apple/Oppi/Core/Services/SessionStore.swift"), assignment);
      write(
        join(repoRoot, "clients/apple/Oppi/Core/Networking/Reader.swift"),
        [
          "let busy = s.status == .busy || s.status != .ready",
          "init(status: Status) { self.status = status; self?.status = status }",
          "// s.status = .stopped was removed",
          'let note = "s.status = .stopped"',
          "",
        ].join("\n"),
      );

      const flagged = findIosLayerViolations(repoRoot)
        .filter((violation) => violation.rule === "ios-session-status-writer")
        .map((violation) => violation.file);

      expect(flagged.sort()).toEqual([router, manager, manager]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags Pi TUI runtime ownership checks outside approved modules", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-pi-tui-check-"));

    try {
      write(
        join(repoRoot, "server/src/random-session-helper.ts"),
        'export function isMirror(session: { runtime?: string }): boolean { return session.runtime === "pi-tui"; }\n',
      );
      write(
        join(repoRoot, "server/src/random-session-mutator.ts"),
        'export function markMirror(session: { runtime?: string }): void { session.runtime = "pi-tui"; }\n',
      );
      write(
        join(repoRoot, "server/src/session-lifecycle-service.ts"),
        'export function isMirror(session: { runtime?: string }): boolean { return session.runtime === "pi-tui"; }\n',
      );

      const violations = findServerLayerViolations(repoRoot);

      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "pi-tui-runtime-ownership-boundary",
            file: "server/src/random-session-helper.ts",
            target: 'runtime == "pi-tui" or runtime = "pi-tui"',
          }),
          expect.objectContaining({
            rule: "pi-tui-runtime-ownership-boundary",
            file: "server/src/random-session-mutator.ts",
            target: 'runtime == "pi-tui" or runtime = "pi-tui"',
          }),
        ]),
      );
      expect(violations).not.toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "pi-tui-runtime-ownership-boundary",
            file: "server/src/session-lifecycle-service.ts",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags concrete identity branches in generic extension-surface server files", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-extension-server-"));

    try {
      write(
        join(repoRoot, "server/src/extension-ui-state.ts"),
        [
          "const hiddenStatusKeys = new Set(['local-only']);",
          "export function route(req: { method: string; statusKey?: string; widgetKey?: string }) {",
          "  if (req.method === 'setStatus') return 'protocol routing is okay';",
          "  if (hiddenStatusKeys.has(req.statusKey)) return 'bad';",
          "  if (req.widgetKey === 'summary') return 'bad';",
          "  return 'ok';",
          "}",
        ].join("\n"),
      );

      const violations = findServerLayerViolations(repoRoot);

      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "extension-surface-no-identity-branch",
            file: "server/src/extension-ui-state.ts",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("allows protocol method routing in generic extension-surface server files", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-extension-method-"));

    try {
      write(
        join(repoRoot, "server/src/extension-ui-state.ts"),
        [
          "export function route(req: { method: string; statusKey?: string }) {",
          "  switch (req.method) {",
          "    case 'setStatus': return req.statusKey ? 'status' : 'none';",
          "    case 'setWidget': return 'widget';",
          "    default: return 'other';",
          "  }",
          "}",
        ].join("\n"),
      );

      const violations = findServerLayerViolations(repoRoot).filter(
        (violation) => violation.rule === "extension-surface-no-identity-branch",
      );

      expect(violations).toEqual([]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags concrete key branches inside the mirror UI bridge proxy", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-mirror-bridge-"));

    try {
      write(
        join(repoRoot, "pi-extensions/oppi-mirror/extensions/oppi-mirror.ts"),
        [
          "function installExtensionUIProxy(ctx: ExtensionContext): void {",
          "  const ui = ctx.ui;",
          "  ui.setWidget = (key: string, content: unknown) => {",
          "    if (key === 'local-only') return;",
          "    return content;",
          "  };",
          "}",
          "  function renderIndicator(ctx: ExtensionContext) { return ctx; }",
        ].join("\n"),
      );

      const violations = findServerLayerViolations(repoRoot);

      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "extension-surface-no-identity-branch",
            file: "pi-extensions/oppi-mirror/extensions/oppi-mirror.ts",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("ignores unrelated tool-renderer code in the mixed mirror file", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-mirror-tool-renderer-"));

    try {
      write(
        join(repoRoot, "pi-extensions/oppi-mirror/extensions/oppi-mirror.ts"),
        [
          "const nativeToolNames = new Set(['read']);",
          "function renderTool(toolName: string) {",
          "  if (nativeToolNames.has(toolName)) return undefined;",
          "  return toolName;",
          "}",
          "function installExtensionUIProxy(ctx: ExtensionContext): void {",
          "  const ui = ctx.ui;",
          "  ui.setStatus = (key: string, text: string) => text;",
          "}",
          "  function renderIndicator(ctx: ExtensionContext) { return ctx; }",
        ].join("\n"),
      );

      const violations = findServerLayerViolations(repoRoot).filter(
        (violation) => violation.rule === "extension-surface-no-identity-branch",
      );

      expect(violations).toEqual([]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("flags concrete identity branches in generic extension-surface Swift files", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-extension-swift-"));

    try {
      write(
        join(repoRoot, "clients/apple/Oppi/Features/Chat/Support/ExtensionSurfacePanel.swift"),
        [
          "import SwiftUI",
          "func route(statusKey: String, widgetKey: String) -> String {",
          '  if statusKey == "local-only" { return "bad" }',
          "  switch widgetKey {",
          '  case "summary": return "bad"',
          '  default: return "ok"',
          "  }",
          "}",
        ].join("\n"),
      );

      const violations = findIosLayerViolations(repoRoot);

      expect(violations).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            rule: "extension-surface-no-identity-branch",
            file: "clients/apple/Oppi/Features/Chat/Support/ExtensionSurfacePanel.swift",
          }),
        ]),
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });
});

describe("Architecture boundary CLI and iOS ownership rules", () => {
  it("rejects unknown scopes", () => {
    const script = "scripts/check-architecture-boundaries.ts";
    const invalid = spawnSync("bun", [script, "--scope", "windows"], {
      cwd: process.cwd(),
      encoding: "utf8",
    });
    expect(invalid.status).not.toBe(0);
    expect(`${invalid.stdout}${invalid.stderr}`).toContain("Invalid --scope value: windows");
  });
  it("defers opens to App Lock only in the open owner", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-open-unlock-"));
    try {
      const forbidden = [
        "clients/apple/Oppi/App/OppiApp.swift",
        "clients/apple/Oppi/Core/Intents/StartQuickSessionIntent.swift",
        "clients/apple/Oppi/Features/QuickSession/QuickSessionTrigger.swift",
      ];
      const allowed = [
        "clients/apple/Oppi/App/AppOpener.swift",
        "clients/apple/Oppi/Core/Services/AppLockService.swift",
      ];
      for (const file of [...forbidden, ...allowed]) {
        write(
          join(repoRoot, file),
          "func open(_ url: URL) { AppLockService.shared.performWhenUnlocked { } }\n",
        );
      }
      write(
        join(repoRoot, "clients/apple/Oppi/CommentOnly.swift"),
        [
          "// AppLockService.shared.performWhenUnlocked { }",
          'let note = "performWhenUnlocked ("',
          "/* performWhenUnlocked( */",
        ].join("\n"),
      );
      const violations = findIosLayerViolations(repoRoot).filter(
        (v) => v.rule === "ios-open-unlock-owner",
      );
      expect(violations.map((v) => v.file).sort()).toEqual(forbidden.sort());
      expect(violations.every((v) => v.line === 1)).toBe(true);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("keeps dictation lifecycle calls in ComposerShared", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-voice-lifecycle-"));
    try {
      const forbidden = [
        "clients/apple/Oppi/Features/QuickSession/QuickSessionModel.swift",
        "clients/apple/Oppi/App/OppiApp.swift",
      ];
      for (const file of forbidden) {
        write(join(repoRoot, file), "func end() async { await manager.cancelRecording() }\n");
      }
      write(
        join(repoRoot, "clients/apple/Oppi/Features/Chat/Composer/ComposerShared.swift"),
        "func end() async { _ = await manager.stopRecording() }\n",
      );
      write(
        join(repoRoot, "clients/apple/Oppi/Core/Services/VoiceInputManager.swift"),
        "func cancelRecording() async {}\n// manager.stopRecording()\n",
      );
      const violations = findIosLayerViolations(repoRoot).filter(
        (v) => v.rule === "ios-voice-lifecycle-owner",
      );
      expect(violations.map((v) => v.file).sort()).toEqual(forbidden.sort());
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("budgets cyclomatic-complexity disables in the timeline hot path", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-cyclomatic-"));
    try {
      const disable = "// swiftlint:disable cyclomatic_complexity\n";
      write(
        join(repoRoot, "clients/apple/OppiCore/Runtime/TimelineReducer.swift"),
        disable.repeat(2),
      );
      write(
        join(repoRoot, "clients/apple/Oppi/Features/Chat/Output/ToolPresentationBuilder.swift"),
        disable,
      );
      write(
        join(
          repoRoot,
          "clients/apple/Oppi/Features/Chat/Timeline/Tool/ToolTimelineRowContent.swift",
        ),
        "struct Row {}\n",
      );
      const violations = findIosLayerViolations(repoRoot).filter(
        (v) => v.rule === "ios-cyclomatic-disable-budget",
      );
      expect(violations.map((v) => v.file).sort()).toEqual([
        "clients/apple/Oppi/Features/Chat/Output/ToolPresentationBuilder.swift",
        "clients/apple/OppiCore/Runtime/TimelineReducer.swift",
      ]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("fails a new production source file over the line budget", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-line-budget-new-"));
    const swift = "clients/apple/Oppi/Features/Chat/Timeline/NewOwnerView.swift";
    const server = "server/src/new-owner.ts";
    const plugin = "server/plugins/notify/new-owner.ts";
    try {
      write(join(repoRoot, swift), sourceLines(1501));
      write(join(repoRoot, server), sourceLines(1501));
      write(join(repoRoot, plugin), sourceLines(1501));
      const ios = findFileLineBudgetViolations(repoRoot, "ios");
      expect(ios.violations.map((v) => [v.file, v.line, v.rule])).toEqual([
        [swift, 1501, "file-line-budget"],
      ]);
      const serverViolations = findFileLineBudgetViolations(repoRoot, "server");
      expect(serverViolations.violations.map((v) => [v.file, v.line, v.rule])).toEqual([
        [plugin, 1501, "file-line-budget"],
        [server, 1501, "file-line-budget"],
      ]);

      // Exactly at the limit is allowed, and a generated file is exempt.
      write(join(repoRoot, swift), sourceLines(1500));
      write(join(repoRoot, server), sourceLines(1500));
      write(join(repoRoot, plugin), sourceLines(1500));
      write(
        join(repoRoot, "clients/apple/Oppi/Core/Telemetry/TelemetryCatalog.generated.swift"),
        sourceLines(2000),
      );
      expect(findFileLineBudgetViolations(repoRoot, "ios").violations).toEqual([]);
      expect(findFileLineBudgetViolations(repoRoot, "server").violations).toEqual([]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("fails a frozen file only once it grows more than 10% past its budget", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-line-budget-frozen-"));
    const frozen = "server/src/durable-harness.ts";
    try {
      writeLineBudgetBaseline(repoRoot, {
        [frozen]: { budget: 1600, reason: "SV2 moves the session host out.", owner: "SV2" },
      });
      // The allowance is 160 lines: 1760 passes, 1761 fails.
      write(join(repoRoot, frozen), sourceLines(1761));
      const grown = findFileLineBudgetViolations(repoRoot, "server");
      expect(grown.violations.map((v) => [v.file, v.line, v.rule])).toEqual([
        [frozen, 1761, "file-line-budget"],
      ]);
      expect(grown.violations[0].reason).toContain(
        "1761 lines; its frozen budget is 1600 and it may grow 160 lines past that",
      );

      write(join(repoRoot, frozen), sourceLines(1760));
      expect(findFileLineBudgetViolations(repoRoot, "server").violations).toEqual([]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("passes a file under its frozen budget and asks for a lower one", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-line-budget-shrink-"));
    const shrinking = "clients/apple/Oppi/Core/Networking/ConnectionCoordinator.swift";
    try {
      writeLineBudgetBaseline(repoRoot, {
        [shrinking]: { budget: 1700, reason: "SC2 moves LAN ranking out.", owner: "SC2" },
      });
      write(join(repoRoot, shrinking), sourceLines(1520));
      const shrunk = findFileLineBudgetViolations(repoRoot, "ios");
      expect(shrunk.violations).toEqual([]);
      expect(shrunk.notices).toContain(
        `${shrinking} is 1520 lines, 180 under its 1700 budget: lower the budget to 1520.`,
      );

      // Less than a 10% allowance under the budget is not worth a notice.
      write(join(repoRoot, shrinking), sourceLines(1600));
      expect(findFileLineBudgetViolations(repoRoot, "ios").notices.join("\n")).not.toContain(
        "lower the budget",
      );

      // A split that lands under the limit drops the entry instead of freezing a new number.
      write(join(repoRoot, shrinking), sourceLines(1400));
      expect(findFileLineBudgetViolations(repoRoot, "ios").notices).toContain(
        `${shrinking} is 1400 lines, under the 1500-line limit: drop its entry from scripts/file-line-budget-baseline.json.`,
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("reports test and debug-harness size without enforcing it", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-line-budget-reported-"));
    const testFile = "clients/apple/OppiTests/Timeline/HugeTests.swift";
    const harnessFile = "clients/apple/OppiDebugHarness/HugeHarness.swift";
    try {
      write(join(repoRoot, testFile), sourceLines(4000));
      write(join(repoRoot, harnessFile), sourceLines(2000));
      write(join(repoRoot, "server/tests/huge.test.ts"), sourceLines(3000));
      const ios = findFileLineBudgetViolations(repoRoot, "ios");
      expect(ios.violations).toEqual([]);
      expect(ios.notices).toContain(
        "file line budget (ios): tests and the debug harness are reported, not enforced; 2 over 1500 lines, 6000 lines together, largest " +
          `${testFile} at 4000.`,
      );
      const server = findFileLineBudgetViolations(repoRoot, "server");
      expect(server.violations).toEqual([]);
      expect(server.notices).toContain(
        "file line budget (server): tests and the debug harness are reported, not enforced; 1 over 1500 lines, 3000 lines together, largest server/tests/huge.test.ts at 3000.",
      );
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("requires the on-device dictation session to set its context before starting analysis", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-speech-context-"));
    const file = "clients/apple/Oppi/Core/Services/AppleOnDeviceVoiceProvider.swift";
    const session = (body: string) =>
      `final class Session {\n  func start() async throws -> DictationStartTimings {\n${body}\n  }\n  func stop() async {}\n}\n`;
    try {
      write(
        join(repoRoot, file),
        session(
          "    try await analyzer.setContext(context)\n    try await analyzer.start(inputSequence: inputs)",
        ),
      );
      const ordered = findIosLayerViolations(repoRoot).filter(
        (v) => v.rule === "ios-speech-context-before-start",
      );
      expect(ordered).toEqual([]);

      write(
        join(repoRoot, file),
        session(
          "    try await analyzer.start(inputSequence: inputs)\n    try await analyzer.setContext(context)",
        ),
      );
      const reversed = findIosLayerViolations(repoRoot).filter(
        (v) => v.rule === "ios-speech-context-before-start",
      );
      expect(reversed.map((v) => v.file)).toEqual([file]);
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });

  it("keeps iOS tests from opening files through #filePath", () => {
    const repoRoot = mkdtempSync(join(tmpdir(), "oppi-arch-filepath-"));
    try {
      const readers = [
        "clients/apple/OppiTests/A.swift",
        "clients/apple/OppiE2ETests/B.swift",
        "clients/apple/OppiPerfTests/C.swift",
        "clients/apple/OppiUITests/F.swift",
      ];
      write(
        join(repoRoot, readers[0]),
        "let u = URL(fileURLWithPath: #filePath).deletingLastPathComponent()\n",
      );
      write(join(repoRoot, readers[1]), "let d = FileManager.default.contents(atPath: #file)\n");
      write(join(repoRoot, readers[2]), "let p = #filePath\nlet u = URL(fileURLWithPath: p)\n");
      write(
        join(repoRoot, readers[3]),
        "func root(_ path: String = #filePath) -> URL { URL(fileURLWithPath: path) }\n",
      );
      // Failure-location defaults and comments are fine; so is #filePath outside the test targets.
      write(
        join(repoRoot, "clients/apple/OppiUITests/D.swift"),
        "func check(file: StaticString = #filePath, line: UInt = #line) {}\nfunc near(_ a: Int, file: String = #file) {}\n// URL(fileURLWithPath: #filePath)\n",
      );
      write(
        join(repoRoot, "clients/apple/OppiShareExtension/E.swift"),
        "let u = URL(fileURLWithPath: #filePath)\n",
      );
      const violations = findIosLayerViolations(repoRoot).filter(
        (v) => v.rule === "ios-test-no-source-paths",
      );
      expect(violations.map((v) => v.file).sort()).toEqual(readers.sort());
    } finally {
      rmSync(repoRoot, { recursive: true, force: true });
    }
  });
});
