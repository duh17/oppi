import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";
import * as ts from "typescript";

import {
  buildExtensionUINotificationMessage,
  buildExtensionUIRequestMessage,
  buildExtensionUISettledMessage,
  createExtensionUINativeRenderContext,
  EXTENSION_NATIVE_UI_RENDER_NATIVE_CAPABILITIES,
  EXTENSION_NATIVE_UI_SERVER_CAPABILITIES,
  EXTENSION_UI_FIRE_AND_FORGET_METHODS,
  EXTENSION_UI_NATIVE_SURFACE_MAX_ACTIVITY_ROWS,
  EXTENSION_UI_NATIVE_SURFACE_MAX_BLOCKS,
  EXTENSION_UI_NATIVE_SURFACE_MAX_DEPTH,
  EXTENSION_UI_NATIVE_SURFACE_MAX_SPANS,
  EXTENSION_UI_NATIVE_SURFACE_MAX_TERMINAL_LINES,
  EXTENSION_UI_NATIVE_SURFACE_MAX_TEXT_BYTES,
  EXTENSION_UI_NATIVE_TABLE_MAX_CELL_CHARS,
  EXTENSION_UI_NATIVE_TABLE_MAX_COLUMNS,
  EXTENSION_UI_NATIVE_TABLE_MAX_ROWS,
  EXTENSION_UI_NATIVE_CHART_MAX_LABELS,
  EXTENSION_UI_NATIVE_CHART_MAX_SERIES,
  EXTENSION_UI_STATUS_TEXT_MAX_CHARS,
  EXTENSION_UI_WORKING_INDICATOR_MAX_FRAMES,
  EXTENSION_UI_WORKING_INDICATOR_MAX_FRAME_CHARS,
  EXTENSION_UI_WORKING_INDICATOR_MAX_INTERVAL_MS,
  EXTENSION_UI_WORKING_INDICATOR_MIN_INTERVAL_MS,
  EXTENSION_UI_WORKING_MESSAGE_MAX_CHARS,
  isExtensionUIFireAndForgetMethod,
  normalizeExtensionUINativeSurface,
  normalizeExtensionUINotifyType,
  normalizeExtensionUIWidgetNativeSurface,
  normalizeExtensionUIWidgetPlacement,
  parseExtensionUIAskResponse,
  parseExtensionUIConfirmResponse,
  parseExtensionUISelectResponse,
  parseExtensionUITextResponse,
} from "../src/extension-ui-contract.js";

const piExtensionTypesUrl = new URL(
  "../node_modules/@earendil-works/pi-coding-agent/dist/core/extensions/types.d.ts",
  import.meta.url,
);
const nativeUIContractUrl = new URL("../../docs/extensions/native-ui.md", import.meta.url);

function currentPiExtensionUIContextMembers(): string[] {
  const sourceFile = ts.createSourceFile(
    piExtensionTypesUrl.pathname,
    readFileSync(piExtensionTypesUrl, "utf8"),
    ts.ScriptTarget.Latest,
    true,
  );
  const members = new Set<string>();

  function visit(node: ts.Node): void {
    if (ts.isInterfaceDeclaration(node) && node.name.text === "ExtensionUIContext") {
      for (const member of node.members) {
        const name = member.name;
        if (name && ts.isIdentifier(name)) {
          members.add(name.text);
        }
      }
    }
    ts.forEachChild(node, visit);
  }

  visit(sourceFile);
  return [...members];
}

describe("extension UI contract", () => {
  it("accounts for every current Pi ExtensionUIContext member in the native contract", () => {
    const piMembers = currentPiExtensionUIContextMembers();
    expect(piMembers).toEqual([
      "select",
      "confirm",
      "input",
      "notify",
      "onTerminalInput",
      "setStatus",
      "setWorkingMessage",
      "setWorkingVisible",
      "setWorkingIndicator",
      "setHiddenThinkingLabel",
      "setWidget",
      "setFooter",
      "setHeader",
      "setTitle",
      "custom",
      "pasteToEditor",
      "setEditorText",
      "getEditorText",
      "editor",
      "addAutocompleteProvider",
      "setEditorComponent",
      "getEditorComponent",
      "theme",
      "getAllThemes",
      "getTheme",
      "setTheme",
      "getToolsExpanded",
      "setToolsExpanded",
    ]);

    const contract = readFileSync(nativeUIContractUrl, "utf8");
    for (const member of piMembers) {
      expect(contract, `Missing native contract mapping for ctx.ui.${member}`).toContain(
        `ctx.ui.${member}`,
      );
    }
  });

  it("pins fire-and-forget methods and leaves blocking UI requests pending", () => {
    expect([...EXTENSION_UI_FIRE_AND_FORGET_METHODS].sort()).toEqual([
      "notify",
      "setHiddenThinkingLabel",
      "setStatus",
      "setTitle",
      "setToolsExpanded",
      "setWidget",
      "setWorkingIndicator",
      "setWorkingMessage",
      "setWorkingVisible",
      "set_editor_text",
    ]);
    expect(isExtensionUIFireAndForgetMethod("setStatus")).toBe(true);
    expect(isExtensionUIFireAndForgetMethod("select")).toBe(false);
    expect(isExtensionUIFireAndForgetMethod("ask")).toBe(false);
  });

  it("advertises only implemented native UI capability levels", () => {
    expect([...EXTENSION_NATIVE_UI_SERVER_CAPABILITIES]).toEqual([
      "extension-native-ui:v1:text-fallback",
      "extension-native-ui:v1:prompt-native",
      "extension-native-ui:v1:surface-native",
      "extension-native-ui:v1:osc8-links",
    ]);
    expect([...EXTENSION_NATIVE_UI_RENDER_NATIVE_CAPABILITIES]).toEqual([
      "extension-native-ui:v1:text-fallback",
      "extension-native-ui:v1:surface-native",
    ]);
    expect(EXTENSION_NATIVE_UI_SERVER_CAPABILITIES).not.toContain(
      "extension-native-ui:v1:interactive-native",
    );
    expect(EXTENSION_NATIVE_UI_SERVER_CAPABILITIES).not.toContain(
      "extension-native-ui:v1:timeline-native",
    );
  });

  it("gives renderNative its context and accepts a plain-object surface unchanged", () => {
    expect(createExtensionUINativeRenderContext()).toEqual({
      target: "oppi-native-v1",
      capabilities: [
        "extension-native-ui:v1:text-fallback",
        "extension-native-ui:v1:surface-native",
      ],
      locale: undefined,
    });

    const surface = {
      version: 1,
      id: "widget:agents",
      source: "widget",
      presentation: { style: "surfacePanel", title: "Agents" },
      blocks: [
        { type: "text", id: "headline", spans: [{ text: "Ready" }] },
        {
          type: "activityList",
          id: "agents",
          rows: [
            {
              id: "child-1",
              title: "Review",
              subtitle: "Running",
              state: "running",
              link: "oppi://session/child-1",
            },
          ],
        },
      ],
      fallback: { lines: ["Ready"] },
    };
    expect(normalizeExtensionUINativeSurface(surface)).toEqual(surface);
  });

  it("builds the canonical dialog request payload seen by all Apple clients", () => {
    expect(
      buildExtensionUIRequestMessage("sess-1", {
        id: "ui-1",
        method: "select",
        title: "Choose",
        options: ["A", "B"],
        message: "Pick one",
        placeholder: "choice",
        prefill: "A",
        timeout: 10_000,
        timeoutAt: 123_456,
        nativeSurface: {
          version: 1,
          id: "request:ignored",
          source: "widget",
          presentation: { style: "surfacePanel" },
          blocks: [{ type: "text", spans: [{ text: "Request-native surfaces are ignored" }] }],
        },
      }),
    ).toEqual({
      type: "extension_ui_request",
      id: "ui-1",
      sessionId: "sess-1",
      method: "select",
      title: "Choose",
      options: ["A", "B"],
      message: "Pick one",
      placeholder: "choice",
      prefill: "A",
      timeout: 10_000,
      timeoutAt: 123_456,
    });
  });

  it("sends dialog timeouts as whole milliseconds the Apple decoder accepts", () => {
    // 1.1 * 1000 === 1100.0000000000002; Swift's Int decoding rejects it and drops the frame.
    for (const method of ["confirm", "ask"] as const) {
      const message = buildExtensionUIRequestMessage("sess-1", {
        id: `ui-${method}`,
        method,
        timeout: 1.1 * 1000,
        timeoutAt: 1_760_000_000_000.4,
      });
      expect(message).toMatchObject({ timeout: 1100, timeoutAt: 1_760_000_000_000 });
    }
    for (const timeout of [0, -5, Number.NaN, Number.POSITIVE_INFINITY]) {
      const message = buildExtensionUIRequestMessage("sess-1", {
        id: "ui-none",
        method: "confirm",
        timeout,
      });
      expect(message).toMatchObject({ timeout: undefined });
    }
  });

  it("sanitizes display-facing dialog text while preserving response values", () => {
    expect(
      buildExtensionUIRequestMessage("sess-1", {
        id: "ui-ansi-1",
        method: "editor",
        title: "\x1b]0;window\x07\x1b[1mEdit plan\x1b[0m",
        message: "\x1b[33mReview before submitting\x1b[0m",
        placeholder: "\x1b[2mPlan text\x1b[0m",
        prefill: "\x1b[32mkeep literal editor text\x1b[0m",
      }),
    ).toMatchObject({
      type: "extension_ui_request",
      id: "ui-ansi-1",
      method: "editor",
      title: "Edit plan",
      message: "Review before submitting",
      placeholder: "Plan text",
      prefill: "\x1b[32mkeep literal editor text\x1b[0m",
    });

    expect(
      buildExtensionUIRequestMessage("sess-1", {
        id: "ui-select-ansi-1",
        method: "select",
        title: "\x1b[1mPick one\x1b[0m",
        options: ["\x1b[32mraw option value\x1b[0m"],
      }),
    ).toMatchObject({
      title: "Pick one",
      options: ["\x1b[32mraw option value\x1b[0m"],
    });
  });

  it("keeps ask requests on the ask-specific payload shape", () => {
    expect(
      buildExtensionUIRequestMessage("sess-1", {
        id: "ask-1",
        method: "ask",
        allowCustom: false,
        questions: [
          {
            id: "q1",
            question: "Proceed?",
            options: [{ value: "yes", label: "Yes" }],
          },
        ],
      }),
    ).toEqual({
      type: "extension_ui_request",
      id: "ask-1",
      sessionId: "sess-1",
      method: "ask",
      questions: [
        {
          id: "q1",
          question: "Proceed?",
          options: [{ value: "yes", label: "Yes" }],
        },
      ],
      allowCustom: false,
      timeout: undefined,
      timeoutAt: undefined,
    });
  });

  it("keeps ask context and option detail Markdown, line breaks included, without terminal escapes", () => {
    const message = buildExtensionUIRequestMessage("sess-1", {
      id: "ask-detail-1",
      method: "ask",
      questions: [
        {
          id: "layout",
          question: "Which layout?",
          context: "\x1b[1mSettings\x1b[0m grew.\n\n![Now](shots/now.png)",
          options: [
            {
              value: "tabs",
              label: "Tabs",
              detail: "## Tabs\n\n[Mockup](\x1b[4mtabs.html\x1b[0m)",
            },
            { value: "list", label: "List" },
          ],
        },
      ],
    });
    expect(message).toMatchObject({
      questions: [
        {
          context: "Settings grew.\n\n![Now](shots/now.png)",
          options: [
            { value: "tabs", detail: "## Tabs\n\n[Mockup](tabs.html)" },
            { value: "list", label: "List" },
          ],
        },
      ],
    });
    const question = (message as { questions: Array<{ options: object[] }> }).questions[0];
    expect(JSON.parse(JSON.stringify(question.options[1]))).toEqual({
      value: "list",
      label: "List",
    });
  });

  it("sanitizes ask display labels without changing option values", () => {
    expect(
      buildExtensionUIRequestMessage("sess-1", {
        id: "ask-ansi-1",
        method: "ask",
        allowCustom: false,
        questions: [
          {
            id: "q1",
            question: "\x1b[1mProceed?\x1b[0m",
            multiSelect: true,
            options: [
              {
                value: "\x1b[32myes\x1b[0m",
                label: "\x1b[32mYes\x1b[0m",
                description: "\x1b[2mRun the command\x1b[0m",
              },
            ],
          },
        ],
      }),
    ).toMatchObject({
      type: "extension_ui_request",
      id: "ask-ansi-1",
      questions: [
        {
          id: "q1",
          question: "Proceed?",
          multiSelect: true,
          options: [
            {
              value: "\x1b[32myes\x1b[0m",
              label: "Yes",
              description: "Run the command",
            },
          ],
        },
      ],
    });
  });

  it("builds canonical fire-and-forget notification and settlement payloads", () => {
    expect(
      buildExtensionUINotificationMessage(
        {
          id: "status-1",
          method: "setStatus",
          statusKey: "build",
          statusText: "Running",
          nativeSurface: {
            version: 1,
            id: "status-native",
            source: "widget",
            presentation: { style: "surfacePanel" },
            blocks: [{ type: "text", spans: [{ text: "Ignored for non-widget notifications" }] }],
          },
        },
        { statusText: undefined },
      ),
    ).toEqual({
      type: "extension_ui_notification",
      method: "setStatus",
      message: undefined,
      notifyType: undefined,
      statusKey: "build",
      statusText: undefined,
      title: undefined,
      text: undefined,
      widgetKey: undefined,
      widgetLines: undefined,
      widgetPlacement: undefined,
    });

    expect(buildExtensionUISettledMessage("sess-1", "ui-1")).toEqual({
      type: "extension_ui_settled",
      id: "ui-1",
      sessionId: "sess-1",
    });
  });

  it("canonicalizes forwarded widget native surface ids for reliable clearing", () => {
    expect(
      buildExtensionUINotificationMessage({
        id: "widget-1",
        method: "setWidget",
        widgetKey: "agents",
        widgetLines: ["Agents"],
        nativeSurface: {
          version: 1,
          id: "extension-chosen-id",
          source: "widget",
          presentation: { style: "surfacePanel" },
          blocks: [],
        },
      }),
    ).toMatchObject({
      type: "extension_ui_notification",
      method: "setWidget",
      widgetKey: "agents",
      nativeSurface: {
        id: "widget:agents",
        source: "widget",
      },
    });
  });

  it("drops invalid widget native surfaces at the shared translation boundary", () => {
    expect(
      buildExtensionUINotificationMessage({
        id: "widget-1",
        method: "setWidget",
        widgetKey: "agents",
        widgetLines: ["Agents"],
        nativeSurface: {
          version: 1,
          id: "extension-chosen-id",
          source: "widget",
          presentation: { style: "inlineCard" },
          blocks: [],
        },
      }),
    ).toEqual({
      type: "extension_ui_notification",
      method: "setWidget",
      message: undefined,
      notifyType: undefined,
      statusKey: undefined,
      statusText: undefined,
      title: undefined,
      text: undefined,
      widgetKey: "agents",
      widgetLines: ["Agents"],
      widgetPlacement: undefined,
    });
  });

  it("promotes OSC-8 widget fallback links into a generic native terminal surface", () => {
    const message = buildExtensionUINotificationMessage({
      id: "widget-link-1",
      method: "setWidget",
      widgetKey: "links",
      widgetLines: ["Open \x1b]8;;oppi://session/child-1\x07child\x1b]8;;\x07 now"],
    });

    expect(message.widgetLines).toEqual(["Open child now"]);
    expect(message.nativeSurface).toMatchObject({
      version: 1,
      id: "widget:links",
      source: "widget",
      presentation: {
        style: "surfacePanel",
        title: "links",
      },
      blocks: [
        {
          type: "terminal",
          id: "terminal-fallback",
          lines: [
            [
              { text: "Open " },
              { text: "child", link: "oppi://session/child-1" },
              { text: " now" },
            ],
          ],
        },
      ],
      fallback: { lines: ["Open child now"] },
    });
  });

  it("promotes styled ANSI widget lines into a generic native terminal surface", () => {
    const message = buildExtensionUINotificationMessage({
      id: "widget-ansi-1",
      method: "setWidget",
      widgetKey: "plain",
      widgetLines: ["\x1b]0;window\x07\x1b[1;32mReady\x1b[0m"],
    });

    expect(message.widgetLines).toEqual(["Ready"]);
    expect(message.nativeSurface).toMatchObject({
      version: 1,
      id: "widget:plain",
      source: "widget",
      blocks: [
        {
          type: "terminal",
          id: "terminal-fallback",
          lines: [[{ text: "Ready", role: "success", traits: ["bold"] }]],
        },
      ],
      fallback: { lines: ["Ready"] },
    });
  });

  it("sanitizes non-SGR terminal control sequences without replacing ordinary widgets", () => {
    const message = buildExtensionUINotificationMessage({
      id: "widget-control-1",
      method: "setWidget",
      widgetKey: "plain",
      widgetLines: ["\x1b]0;window\x07Ready\x1b[2K"],
    });

    expect(message.widgetLines).toEqual(["Ready"]);
    expect(message.nativeSurface).toBeUndefined();
  });

  it("sanitizes display-facing notification text without changing editor handoff text", () => {
    expect(
      buildExtensionUINotificationMessage({
        id: "notify-ansi-1",
        method: "notify",
        message: "\x1b]0;window\x07\x1b[33mNeeds review\x1b[0m",
      }),
    ).toMatchObject({
      type: "extension_ui_notification",
      method: "notify",
      message: "Needs review",
    });

    expect(
      buildExtensionUINotificationMessage({
        id: "status-ansi-1",
        method: "setStatus",
        statusKey: "build",
        statusText: "\x1b[32mRunning\x1b[0m",
        title: "\x1b[1mBuild status\x1b[0m",
      }),
    ).toMatchObject({
      type: "extension_ui_notification",
      method: "setStatus",
      statusKey: "build",
      statusText: "Running",
      title: "Build status",
    });

    expect(
      buildExtensionUINotificationMessage({
        id: "editor-text-1",
        method: "set_editor_text",
        text: "\x1b[32mkeep literal editor text\x1b[0m",
      }),
    ).toMatchObject({
      type: "extension_ui_notification",
      method: "set_editor_text",
      text: "\x1b[32mkeep literal editor text\x1b[0m",
    });
  });

  it("normalizes working-row notifications for native timeline rendering", () => {
    expect(
      buildExtensionUINotificationMessage({
        id: "working-message-1",
        method: "setWorkingMessage",
        message: "\x1b[33mRunning checks\x1b[0m",
      }),
    ).toMatchObject({
      type: "extension_ui_notification",
      method: "setWorkingMessage",
      message: "Running checks",
    });

    expect(
      buildExtensionUINotificationMessage({
        id: "working-visible-1",
        method: "setWorkingVisible",
        workingVisible: false,
      }),
    ).toMatchObject({
      type: "extension_ui_notification",
      method: "setWorkingVisible",
      workingVisible: false,
    });

    expect(
      buildExtensionUINotificationMessage({
        id: "working-indicator-1",
        method: "setWorkingIndicator",
        workingIndicator: {
          frames: ["\x1b[32m●\x1b[0m", "\x1b[32m○\x1b[0m"],
          intervalMs: 125.4,
        },
      }),
    ).toMatchObject({
      type: "extension_ui_notification",
      method: "setWorkingIndicator",
      workingIndicator: {
        frames: ["●", "○"],
        intervalMs: 125,
      },
    });

    expect(
      buildExtensionUINotificationMessage({
        id: "thinking-label-1",
        method: "setHiddenThinkingLabel",
        hiddenThinkingLabel: "\x1b[35mPrivate reasoning\x1b[0m",
      }),
    ).toMatchObject({
      type: "extension_ui_notification",
      method: "setHiddenThinkingLabel",
      hiddenThinkingLabel: "Private reasoning",
    });

    expect(
      buildExtensionUINotificationMessage({
        id: "tools-expanded-1",
        method: "setToolsExpanded",
        toolsExpanded: true,
      }),
    ).toMatchObject({
      type: "extension_ui_notification",
      method: "setToolsExpanded",
      toolsExpanded: true,
    });
  });

  it("bounds working-row and status payloads before native rendering", () => {
    const longFrame = "x".repeat(EXTENSION_UI_WORKING_INDICATOR_MAX_FRAME_CHARS + 8);
    const frames = Array.from(
      { length: EXTENSION_UI_WORKING_INDICATOR_MAX_FRAMES + 8 },
      (_, index) => `${longFrame}${index}`,
    );

    const boundedLow = buildExtensionUINotificationMessage({
      id: "working-indicator-bounds-1",
      method: "setWorkingIndicator",
      workingIndicator: {
        frames,
        intervalMs: 1,
      },
    });
    expect(boundedLow).toMatchObject({
      workingIndicator: {
        frames: expect.arrayContaining([
          `${"x".repeat(EXTENSION_UI_WORKING_INDICATOR_MAX_FRAME_CHARS - 1)}…`,
        ]),
        intervalMs: EXTENSION_UI_WORKING_INDICATOR_MIN_INTERVAL_MS,
      },
    });
    if (boundedLow.type !== "extension_ui_notification") {
      throw new Error("expected extension UI notification");
    }
    expect(boundedLow.workingIndicator?.frames).toHaveLength(
      EXTENSION_UI_WORKING_INDICATOR_MAX_FRAMES,
    );

    expect(
      buildExtensionUINotificationMessage({
        id: "working-indicator-bounds-3",
        method: "setWorkingIndicator",
        workingIndicator: {
          frames: ["●"],
          intervalMs: EXTENSION_UI_WORKING_INDICATOR_MAX_INTERVAL_MS + 10_000,
        },
      }),
    ).toMatchObject({
      workingIndicator: {
        intervalMs: EXTENSION_UI_WORKING_INDICATOR_MAX_INTERVAL_MS,
      },
    });

    const boundedWorkingMessage = buildExtensionUINotificationMessage({
      id: "working-message-bounds-1",
      method: "setWorkingMessage",
      message: "w".repeat(EXTENSION_UI_WORKING_MESSAGE_MAX_CHARS + 20),
    });
    if (boundedWorkingMessage.type !== "extension_ui_notification") {
      throw new Error("expected extension UI notification");
    }
    expect(boundedWorkingMessage.message).toHaveLength(EXTENSION_UI_WORKING_MESSAGE_MAX_CHARS);

    const boundedStatus = buildExtensionUINotificationMessage({
      id: "status-bounds-1",
      method: "setStatus",
      statusKey: "working-words",
      statusText: "s".repeat(EXTENSION_UI_STATUS_TEXT_MAX_CHARS + 20),
    });
    if (boundedStatus.type !== "extension_ui_notification") {
      throw new Error("expected extension UI notification");
    }
    expect(boundedStatus.statusText).toHaveLength(EXTENSION_UI_STATUS_TEXT_MAX_CHARS);
  });

  it("normalizes notification metadata to Pi-shaped values", () => {
    expect(normalizeExtensionUINotifyType("warning")).toBe("warning");
    expect(normalizeExtensionUINotifyType("success")).toBeUndefined();
    expect(normalizeExtensionUIWidgetPlacement("aboveEditor")).toBe("aboveEditor");
    expect(normalizeExtensionUIWidgetPlacement("above-editor")).toBeUndefined();

    expect(
      buildExtensionUINotificationMessage({
        id: "widget-meta-1",
        method: "setWidget",
        widgetKey: "review",
        widgetLines: ["Review active"],
        notifyType: "warning",
        widgetPlacement: "aboveEditor",
      }),
    ).toMatchObject({
      type: "extension_ui_notification",
      notifyType: "warning",
      widgetPlacement: "aboveEditor",
    });

    expect(
      buildExtensionUINotificationMessage({
        id: "widget-meta-2",
        method: "setWidget",
        widgetKey: "review",
        widgetLines: ["Review active"],
        notifyType: "success",
        widgetPlacement: "above-editor",
      }),
    ).toMatchObject({
      type: "extension_ui_notification",
      notifyType: undefined,
      widgetPlacement: undefined,
    });
  });

  it("normalizes only the current widget native surface envelope", () => {
    expect(
      normalizeExtensionUINativeSurface({
        version: 1,
        id: "widget:agents",
        source: "widget",
        presentation: { style: "surfacePanel", title: "Agents" },
        blocks: [{ type: "activityList", rows: [] }],
      }),
    ).toMatchObject({
      id: "widget:agents",
      source: "widget",
      presentation: { style: "surfacePanel", title: "Agents" },
    });

    expect(
      normalizeExtensionUINativeSurface({
        version: 1,
        id: "request:plan",
        source: "custom",
        presentation: { style: "sheet" },
        blocks: [],
      }),
    ).toBeUndefined();
    expect(
      normalizeExtensionUINativeSurface({
        version: 1,
        id: "widget:agents",
        source: "widget",
        presentation: { style: "inlineCard" },
        blocks: [],
      }),
    ).toBeUndefined();
    expect(
      normalizeExtensionUINativeSurface(
        {
          version: 1,
          id: "widget:agents",
          source: "widget",
          presentation: { style: "surfacePanel" },
          blocks: [{ type: "text", spans: [{ text: "too large" }] }],
        },
        { maxBytes: 16 },
      ),
    ).toBeUndefined();
  });

  it("keeps a widget's pane hints, and drops ones the host cannot draw", () => {
    const widget = {
      version: 1,
      id: "widget:agents",
      source: "widget",
      presentation: {
        style: "surfacePanel",
        title: "Agents",
        subtitle: "1 running",
        icon: "person.2",
        size: "narrow",
      },
      blocks: [{ type: "text", id: "summary", spans: [{ text: "1 agent running" }] }],
    };
    expect(normalizeExtensionUINativeSurface(widget)?.presentation).toEqual(widget.presentation);
    const unknown = { ...widget, presentation: { ...widget.presentation, icon: "flame", size: 3 } };
    // A classic widget's hint is decoration: the widget still shows, without it.
    expect(normalizeExtensionUINativeSurface(unknown)?.presentation).toEqual({
      style: "surfacePanel",
      title: "Agents",
      subtitle: "1 running",
    });
  });

  it("keeps bounded future native blocks forward-compatible", () => {
    expect(
      normalizeExtensionUINativeSurface({
        version: 1,
        id: "widget:future",
        source: "widget",
        presentation: { style: "surfacePanel", title: "Future" },
        blocks: [{ type: "futureBlock", id: "f1" }],
        fallback: { lines: ["future fallback"] },
      }),
    ).toMatchObject({
      id: "widget:future",
      blocks: [{ type: "futureBlock", id: "f1" }],
      fallback: { lines: ["future fallback"] },
    });
  });

  it("enforces explicit native surface structural limits", () => {
    const surface = (blocks: unknown[]) => ({
      version: 1,
      id: "widget:limited",
      source: "widget",
      presentation: { style: "surfacePanel" },
      blocks,
    });
    const nested = (depth: number): unknown =>
      depth <= 1
        ? { type: "text", spans: [{ text: "nested" }] }
        : { type: "section", blocks: [nested(depth - 1)] };
    const many = <T>(count: number, make: (index: number) => T): T[] =>
      Array.from({ length: count }, (_, index) => make(index));
    const fitsAndOneOver = (make: (count: number) => unknown[], limit: number) => {
      expect(normalizeExtensionUINativeSurface(surface(make(limit)))).toBeDefined();
      expect(normalizeExtensionUINativeSurface(surface(make(limit + 1)))).toBeUndefined();
    };

    fitsAndOneOver(
      (count) => many(count, () => ({ type: "divider" })),
      EXTENSION_UI_NATIVE_SURFACE_MAX_BLOCKS,
    );
    fitsAndOneOver((count) => [nested(count)], EXTENSION_UI_NATIVE_SURFACE_MAX_DEPTH);
    fitsAndOneOver(
      (count) => [{ type: "text", spans: many(count, () => ({ text: "x" })) }],
      EXTENSION_UI_NATIVE_SURFACE_MAX_SPANS,
    );
    // Ids and titles share the text budget, so check well under and just over it.
    const markdown = (length: number) =>
      surface([{ type: "markdown", markdown: "x".repeat(length) }]);
    expect(
      normalizeExtensionUINativeSurface(markdown(EXTENSION_UI_NATIVE_SURFACE_MAX_TEXT_BYTES / 2)),
    ).toBeDefined();
    expect(
      normalizeExtensionUINativeSurface(markdown(EXTENSION_UI_NATIVE_SURFACE_MAX_TEXT_BYTES + 1)),
    ).toBeUndefined();
    fitsAndOneOver(
      (count) => [{ type: "terminal", lines: many(count, () => [{ text: "x" }]) }],
      EXTENSION_UI_NATIVE_SURFACE_MAX_TERMINAL_LINES,
    );
    fitsAndOneOver(
      (count) => [
        { type: "activityList", rows: many(count, (index) => ({ id: `r${index}`, title: "r" })) },
      ],
      EXTENSION_UI_NATIVE_SURFACE_MAX_ACTIVITY_ROWS,
    );
  });

  it("accepts a row's since only as a finite, non-negative time", () => {
    const surface = (since: unknown) => ({
      version: 1,
      id: "widget:jobs",
      source: "widget",
      presentation: { style: "surfacePanel" },
      blocks: [{ type: "activityList", rows: [{ id: "bash-1", title: "bash-1", since }] }],
    });

    expect(normalizeExtensionUINativeSurface(surface(1_762_800_000_000))).toMatchObject({
      blocks: [{ rows: [{ since: 1_762_800_000_000 }] }],
    });
    for (const since of [-1, Number.NaN, Number.POSITIVE_INFINITY, "1762800000000"])
      expect(normalizeExtensionUINativeSurface(surface(since))).toBeUndefined();
  });

  it("accepts row disclosure blocks and raw terminal text inside the same budgets", () => {
    const surface = (text: string, extra: Record<string, unknown> = {}) => ({
      version: 1,
      id: "widget:jobs",
      source: "widget",
      presentation: { style: "surfacePanel" },
      blocks: [
        {
          type: "activityList",
          rows: [
            {
              id: "bash-1",
              title: "bash-1",
              blocks: [{ type: "terminal", id: "output:bash-1", text, ...extra }],
            },
          ],
        },
      ],
    });
    const raw = "\u001b[32mok\u001b[0m 50%\r100%";

    expect(normalizeExtensionUINativeSurface(surface(raw))).toMatchObject({
      blocks: [{ rows: [{ blocks: [{ type: "terminal", text: raw }] }] }],
    });
    // Raw text counts against the text budget; row blocks against depth.
    expect(
      normalizeExtensionUINativeSurface(
        surface("x".repeat(EXTENSION_UI_NATIVE_SURFACE_MAX_TEXT_BYTES + 1)),
      ),
    ).toBeUndefined();
    // A row's blocks sit two levels below the list, so sections inside them reach the depth cap.
    const rowWithSections = (sections: number) => {
      let block: unknown = { type: "terminal", text: raw };
      for (let index = 0; index < sections; index += 1)
        block = { type: "section", blocks: [block] };
      return {
        ...surface(raw),
        blocks: [
          { type: "activityList", rows: [{ id: "bash-1", title: "bash-1", blocks: [block] }] },
        ],
      };
    };
    const sectionsThatFit = EXTENSION_UI_NATIVE_SURFACE_MAX_DEPTH - 3;
    expect(normalizeExtensionUINativeSurface(rowWithSections(sectionsThatFit))).toBeDefined();
    expect(normalizeExtensionUINativeSurface(rowWithSections(sectionsThatFit + 1))).toBeUndefined();
    // A terminal block needs lines or text.
    expect(
      normalizeExtensionUINativeSurface({
        ...surface(raw),
        blocks: [{ type: "terminal", id: "empty" }],
      }),
    ).toBeUndefined();
    expect(normalizeExtensionUINativeSurface(surface(raw, { text: 42 }))).toBeUndefined();
  });

  it("normalizes and canonicalizes widget native surface ids at the translation boundary", () => {
    expect(
      normalizeExtensionUIWidgetNativeSurface(
        {
          version: 1,
          id: "extension-chosen-id",
          source: "widget",
          presentation: { style: "surfacePanel", title: "Agents" },
          blocks: [{ type: "activityList", rows: [] }],
        },
        "agents",
      ),
    ).toMatchObject({
      id: "widget:agents",
      source: "widget",
      presentation: { style: "surfacePanel", title: "Agents" },
    });

    expect(
      normalizeExtensionUIWidgetNativeSurface(
        {
          version: 1,
          id: "widget:agents",
          source: "widget",
          presentation: { style: "inlineCard" },
          blocks: [],
        },
        "agents",
      ),
    ).toBeUndefined();
    expect(
      normalizeExtensionUIWidgetNativeSurface(
        {
          version: 1,
          id: "widget:agents",
          source: "widget",
          presentation: { style: "surfacePanel" },
          blocks: [],
        },
        undefined,
      ),
    ).toBeUndefined();
  });

  it("maps ask responses to Pi-compatible ask results", () => {
    expect(
      parseExtensionUIAskResponse({
        id: "ask-1",
        value: JSON.stringify({ scope: "small", tools: ["jest", "vitest"] }),
      }),
    ).toEqual({
      answers: { scope: "small", tools: ["jest", "vitest"] },
      allIgnored: false,
    });

    expect(parseExtensionUIAskResponse({ id: "ask-1", cancelled: true })).toEqual({
      answers: {},
      allIgnored: true,
    });

    expect(() => parseExtensionUIAskResponse({ id: "ask-1", value: "not-json" })).toThrow(
      /Malformed ask response:/,
    );
  });

  it("maps dialog responses to Pi-compatible return values", () => {
    expect(parseExtensionUISelectResponse({ id: "select-1", value: "Allow once" })).toBe(
      "Allow once",
    );
    expect(parseExtensionUISelectResponse({ id: "select-1", cancelled: true })).toBeUndefined();

    expect(parseExtensionUIConfirmResponse({ id: "confirm-1", confirmed: true })).toBe(true);
    expect(parseExtensionUIConfirmResponse({ id: "confirm-1", cancelled: true })).toBe(false);

    expect(parseExtensionUITextResponse({ id: "input-1", value: "typed text" })).toBe("typed text");
    expect(parseExtensionUITextResponse({ id: "input-1", cancelled: true })).toBeUndefined();
  });

  it("clips over-limit table and chart blocks and drops malformed ones", () => {
    const envelope = (blocks: unknown[]) => ({
      version: 1,
      id: "widget:data",
      source: "widget",
      presentation: { style: "surfacePanel", title: "sales.db" },
      blocks,
    });

    const clippedTable = normalizeExtensionUINativeSurface(
      envelope([
        {
          type: "table",
          id: "result",
          columns: Array.from(
            { length: EXTENSION_UI_NATIVE_TABLE_MAX_COLUMNS + 2 },
            (_, i) => `c${i}`,
          ),
          rows: Array.from({ length: EXTENSION_UI_NATIVE_TABLE_MAX_ROWS + 5 }, (_, row) => [
            row === 0 ? "x".repeat(EXTENSION_UI_NATIVE_TABLE_MAX_CELL_CHARS + 8) : `r${row}`,
            row,
            null,
          ]),
        },
      ]),
    );
    expect(clippedTable?.blocks[0]).toMatchObject({
      type: "table",
      truncated: true,
    });
    const table = clippedTable?.blocks[0] as {
      columns: string[];
      rows: unknown[][];
    };
    expect(table.columns).toHaveLength(EXTENSION_UI_NATIVE_TABLE_MAX_COLUMNS);
    expect(table.rows).toHaveLength(EXTENSION_UI_NATIVE_TABLE_MAX_ROWS);
    expect(table.rows[0]?.[0]).toHaveLength(EXTENSION_UI_NATIVE_TABLE_MAX_CELL_CHARS);

    const clippedChart = normalizeExtensionUINativeSurface(
      envelope([
        {
          type: "chart",
          kind: "bar",
          labels: Array.from(
            { length: EXTENSION_UI_NATIVE_CHART_MAX_LABELS + 3 },
            (_, i) => `l${i}`,
          ),
          series: Array.from({ length: EXTENSION_UI_NATIVE_CHART_MAX_SERIES + 2 }, (_, i) => ({
            name: `s${i}`,
            values: Array.from({ length: EXTENSION_UI_NATIVE_CHART_MAX_LABELS + 3 }, () => i),
          })),
        },
      ]),
    );
    expect(clippedChart?.blocks[0]).toMatchObject({ type: "chart", kind: "bar", truncated: true });
    const chart = clippedChart?.blocks[0] as {
      labels: string[];
      series: unknown[];
    };
    expect(chart.labels).toHaveLength(EXTENSION_UI_NATIVE_CHART_MAX_LABELS);
    expect(chart.series).toHaveLength(EXTENSION_UI_NATIVE_CHART_MAX_SERIES);

    const dropped = normalizeExtensionUINativeSurface(
      envelope([
        { type: "text", spans: [{ text: "kept" }] },
        { type: "table", columns: "nope", rows: [] },
        { type: "chart", kind: "radar", labels: ["a"], series: [{ values: [1] }] },
        { type: "chart", kind: "bar", labels: ["a"], series: [{ values: ["x"] }] },
      ]),
    );
    expect(dropped?.blocks).toEqual([{ type: "text", spans: [{ text: "kept" }] }]);

    const nested = normalizeExtensionUINativeSurface(
      envelope([
        {
          type: "activityList",
          rows: [
            {
              id: "parent",
              title: "parent",
              children: [
                {
                  id: "child",
                  title: "child",
                  blocks: [
                    { type: "text", spans: [{ text: "kept" }] },
                    { type: "table", columns: "nope", rows: [] },
                  ],
                },
              ],
            },
          ],
        },
      ]),
    );
    expect(nested?.blocks).toEqual([
      {
        type: "activityList",
        rows: [
          {
            id: "parent",
            title: "parent",
            children: [
              {
                id: "child",
                title: "child",
                blocks: [{ type: "text", spans: [{ text: "kept" }] }],
              },
            ],
          },
        ],
      },
    ]);
  });
});
