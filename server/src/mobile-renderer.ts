/**
 * Mobile tool renderer registry.
 *
 * Pre-renders styled summary segments for iOS tool call display.
 * Parallels pi's TUI `renderCall`/`renderResult` pattern but produces
 * serializable StyledSegment[] instead of TUI Component objects.
 *
 * Sources (load order, later overrides earlier):
 * 1. Built-in renderers (bash, read, edit, write, grep, find, ls, todo)
 * 2. User renderers (~/.pi/agent/mobile-renderers/*.ts)
 *
 * User renderers live in a dedicated directory separate from pi extensions
 * so the pi CLI doesn't try to load them as extensions. Finding them on disk is
 * `mobile-renderer-files.ts`, so the registry runs where there is no file system (the
 * on-device runtime, clients/apple/PiDeviceKit).
 */

import { createLogger } from "./logger.js";
import type {
  StyledSegment,
  ToolDisplay,
  ToolInputPresentation,
  ToolOutputPresentation,
  ToolOutputAvailability,
} from "./types.js";

import { BUILTIN_RENDERERS, validatedSegments } from "./mobile-renderer-segments.js";
import {
  BUILTIN_INPUT_PRESENTATIONS,
  BUILTIN_OUTPUT_PRESENTATIONS,
  validatedInputPresentation,
  resolveOutputPresentation,
} from "./mobile-renderer-facts.js";
import { outputAvailability } from "./mobile-renderer-availability.js";
import { asRecord } from "./json-shape.js";
import { genericToolIcon, resolveToolDisplay } from "./mobile-renderer-display.js";
export { resolveToolDisplay };
export type { StyledSegment } from "./types.js";
export interface MobileToolRenderer {
  /** SF Symbol name the tool's rows lead with when Oppi declares none for it (`ToolDisplay.icon`). */
  icon?: string;
  inputPresentation?: ToolInputPresentation;
  outputPresentation?: ToolOutputPresentation;
  renderCall(args: Record<string, unknown>): StyledSegment[];
  /** `output` is the result's text as the model read it, live and in history alike. */
  renderResult(details: unknown, isError: boolean, output?: string): StyledSegment[];
}

export class MobileRendererRegistry {
  private readonly log = createLogger();
  private readonly invalidWarnings = new Set<string>();
  private renderers = new Map<string, MobileToolRenderer>();
  private readonly phoneToolPrefix: string | undefined;

  /** `phoneToolPrefix`: `""` on This iPhone, whose phone tools go by their own names. */
  constructor(options: { phoneToolPrefix?: string } = {}) {
    this.phoneToolPrefix = options.phoneToolPrefix;
    // Load built-in renderers
    for (const [name, renderer] of Object.entries(BUILTIN_RENDERERS)) {
      this.renderers.set(name, {
        ...renderer,
        inputPresentation: BUILTIN_INPUT_PRESENTATIONS[name],
        outputPresentation: BUILTIN_OUTPUT_PRESENTATIONS[name],
      });
    }
  }

  /** Register a renderer (extension sidecar or config override). */
  register(toolName: string, renderer: MobileToolRenderer): void {
    this.renderers.set(toolName, renderer);
  }

  /** Register multiple renderers from a sidecar module. */
  registerAll(renderers: Record<string, MobileToolRenderer>): void {
    for (const [name, renderer] of Object.entries(renderers)) {
      if (
        renderer &&
        typeof renderer.renderCall === "function" &&
        typeof renderer.renderResult === "function"
      ) {
        this.renderers.set(name, renderer);
      }
    }
  }

  /** Static producer metadata is shared by live events and trace replay. */
  inputPresentation(toolName: string): ToolInputPresentation | undefined {
    const renderer = this.renderers.get(toolName);
    const value = renderer?.inputPresentation;
    if (value === undefined) {
      return renderer ? undefined : BUILTIN_INPUT_PRESENTATIONS[toolName];
    }
    return validatedInputPresentation(value, () =>
      this.warnInvalidRenderer(toolName, "input", "invalid inputPresentation.fields"),
    );
  }

  /** Explicit result facts win over the current registry's static declaration. */
  outputPresentation(toolName: string, details?: unknown): ToolOutputPresentation | undefined {
    return resolveOutputPresentation(
      this.renderers.has(toolName)
        ? this.renderers.get(toolName)?.outputPresentation
        : BUILTIN_OUTPUT_PRESENTATIONS[toolName],
      details,
    );
  }

  /** Content overrides can be retained before large details are discarded.
   * Declaration-owned effects are attached later, once the tool is associated.
   */
  outputPresentationOverride(details: unknown): ToolOutputPresentation | undefined {
    return resolveOutputPresentation(undefined, details);
  }

  /** `resolveToolDisplay`, with `fallbackIcon` when Oppi names no icon for the tool. */
  toolDisplay(
    name: string,
    definition?: { label?: string; namespace?: { name: string } },
    details?: unknown,
    configuredServerNames?: readonly string[],
  ): ToolDisplay | undefined {
    return resolveToolDisplay(name, definition, details, configuredServerNames, {
      fallback: this.fallbackIcon(name),
      phoneToolPrefix: this.phoneToolPrefix,
    });
  }

  /** The icon a tool's rows lead with when Oppi names none for it: its renderer's, else MCP's. */
  fallbackIcon(name: string): string | undefined {
    return this.renderers.get(name)?.icon ?? genericToolIcon(name);
  }

  /** Shared live/history projection of Pi result availability. Never expose a path. */
  outputAvailability(details: unknown): ToolOutputAvailability {
    return outputAvailability(details);
  }

  /** Render call segments, returning undefined if no renderer or on error. */
  renderCall(toolName: string, args: Record<string, unknown>): StyledSegment[] | undefined {
    const renderer = this.renderers.get(toolName);
    if (!renderer) return undefined;
    try {
      return validatedSegments(renderer.renderCall(args), (reason) =>
        this.warnInvalidRenderer(toolName, "call", reason),
      );
    } catch (error) {
      this.warnInvalidRenderer(
        toolName,
        "call",
        error instanceof Error ? error.message : String(error),
      );
      return undefined;
    }
  }

  /** Render result segments, returning undefined if no renderer or on error. */
  renderResult(
    toolName: string,
    details: unknown,
    isError: boolean,
    output?: string,
  ): StyledSegment[] | undefined {
    const renderer = this.renderers.get(toolName);
    if (!renderer) return undefined;
    try {
      return validatedSegments(renderer.renderResult(details, isError, output), (reason) =>
        this.warnInvalidRenderer(toolName, "result", reason),
      );
    } catch (error) {
      this.warnInvalidRenderer(
        toolName,
        "result",
        error instanceof Error ? error.message : String(error),
      );
      return undefined;
    }
  }

  private warnInvalidRenderer(
    toolName: string,
    phase: "call" | "result" | "input",
    reason: string,
  ): void {
    const key = `${toolName}\u0000${phase}\u0000${reason}`;
    if (this.invalidWarnings.has(key)) return;
    this.invalidWarnings.add(key);
    this.log.warn("mobile_renderer.invalid_segments", { toolName, phase, reason });
  }

  /** Number of registered renderers. */
  get size(): number {
    return this.renderers.size;
  }

  /** Check if a tool has a renderer. */
  has(toolName: string): boolean {
    return this.renderers.has(toolName);
  }

  /**
   * Load a single renderer module and register its tools.
   *
   * Renderer modules export a default object keyed by tool name:
   * ```ts
   * export default {
   *   remember: { icon: "brain", renderCall(args) {...}, renderResult(details, isError) {...} },
   *   recall:   { renderCall(args) {...}, renderResult(details, isError) {...} },
   * }
   * ```
   *
   * Node 25+ natively imports .ts files (type stripping).
   */
  async loadRenderer(filePath: string): Promise<{ loaded: string[]; errors: string[] }> {
    const loaded: string[] = [];
    const errors: string[] = [];

    try {
      const mod = await import(filePath);
      const renderers = mod.default ?? mod;

      if (typeof renderers !== "object" || renderers === null) {
        errors.push(`${filePath}: default export is not an object`);
        return { loaded, errors };
      }

      for (const [toolName, renderer] of Object.entries(renderers)) {
        const candidate = asRecord(renderer);
        const renderCall = candidate?.renderCall;
        const renderResult = candidate?.renderResult;

        if (typeof renderCall === "function" && typeof renderResult === "function") {
          const icon = typeof candidate?.icon === "string" ? candidate.icon.trim() : "";
          this.renderers.set(toolName, {
            ...(icon ? { icon } : {}),
            renderCall: (args) => renderCall(args) as StyledSegment[],
            renderResult: (details, isError, output) =>
              renderResult(details, isError, output) as StyledSegment[],
            ...(candidate?.inputPresentation !== undefined
              ? { inputPresentation: candidate.inputPresentation as ToolInputPresentation }
              : {}),
            ...(candidate?.outputPresentation !== undefined
              ? { outputPresentation: candidate.outputPresentation as ToolOutputPresentation }
              : {}),
          });
          loaded.push(toolName);
        } else {
          errors.push(`${filePath}: "${toolName}" missing renderCall or renderResult`);
        }
      }
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : String(err);
      errors.push(`${filePath}: ${message}`);
    }

    return { loaded, errors };
  }

  /**
   * Load renderer files in order (`discoverMobileRenderers`): a later file replaces an earlier
   * one's renderer for the same tool. Returns summary of what was loaded and any errors.
   */
  async loadAllRenderers(
    files: readonly string[],
  ): Promise<{ loaded: string[]; errors: string[] }> {
    const allLoaded: string[] = [];
    const allErrors: string[] = [];

    for (const filePath of files) {
      const { loaded, errors } = await this.loadRenderer(filePath);
      allLoaded.push(...loaded);
      allErrors.push(...errors);
    }

    return { loaded: allLoaded, errors: allErrors };
  }
}
