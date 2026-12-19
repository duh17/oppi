/**
 * How the server-resource routes log and answer a failed Pi resource or Pi configuration
 * operation. Shared by `/server/resources/*` and `/model-jobs`, which both edit Pi's settings.
 */
import type { ServerResponse } from "node:http";

import { createLogger } from "./logger.js";
import { httpStatusForPiResourceError } from "./settings/pi-resource-errors.js";

const MAX_CAUSAL_MESSAGE_CHARS = 512;
const log = createLogger({ base: { component: "route_server_resources" } });

export type ResourceOperation = "catalog" | "detail" | "file" | "mutation" | "guide_persistence";
export type ResourceKind = "skill" | "extension" | "mobile_output_guide" | "pi_config";
type ErrorCategory =
  | "conflict"
  | "fsync_failed"
  | "loader"
  | "malformed_settings"
  | "not_found"
  | "permission_denied"
  | "rename_failed"
  | "unknown"
  | "validation"
  | "write_failed";

interface ErrorDiagnostic {
  category: ErrorCategory;
  message: string;
}

/** The route helper that answers an error; `RouteHelpers` satisfies it. */
interface ErrorAnswer {
  error(res: ServerResponse, status: number, message: string): void;
}

const ERROR_DIAGNOSTICS: Record<ErrorCategory, ErrorDiagnostic> = {
  conflict: { category: "conflict", message: "settings revision conflict" },
  fsync_failed: { category: "fsync_failed", message: "settings fsync failed" },
  loader: { category: "loader", message: "Pi resource loader failed" },
  malformed_settings: { category: "malformed_settings", message: "Pi settings are malformed" },
  not_found: { category: "not_found", message: "resource was not found" },
  permission_denied: { category: "permission_denied", message: "filesystem access denied" },
  rename_failed: { category: "rename_failed", message: "settings rename failed" },
  unknown: { category: "unknown", message: "server resource operation failed" },
  validation: { category: "validation", message: "request body validation failed" },
  write_failed: { category: "write_failed", message: "settings write failed" },
};

export function errorForPiConfig(
  res: ServerResponse,
  helpers: ErrorAnswer,
  operation: Extract<ResourceOperation, "catalog" | "mutation">,
  cause: unknown,
): void {
  if (httpStatusForPiResourceError(cause, 500) === 400 && cause instanceof Error) {
    logRouteRejected(operation, "pi_config", "validation");
    helpers.error(res, 400, cause.message);
    return;
  }
  logRouteFailure(operation, "pi_config", cause);
  const action = operation === "mutation" ? "update" : "load";
  helpers.error(res, 500, `Unable to ${action} Pi configuration`);
}

export function logRouteFailure(
  operation: ResourceOperation,
  resourceKind: ResourceKind,
  cause: unknown,
): void {
  const diagnostic = classifyError(cause);
  log.error("server_resources.route_failed", {
    operation,
    resourceKind,
    category: diagnostic.category,
    message: diagnostic.message,
  });
}

export function logRouteRejected(
  operation: ResourceOperation,
  resourceKind: ResourceKind,
  category: Extract<ErrorCategory, "conflict" | "not_found" | "permission_denied" | "validation">,
): void {
  const diagnostic = ERROR_DIAGNOSTICS[category];
  log.info("server_resources.route_rejected", {
    operation,
    resourceKind,
    category: diagnostic.category,
    message: diagnostic.message,
  });
}

function classifyError(cause: unknown): ErrorDiagnostic {
  if (httpStatusForPiResourceError(cause, 500) === 404) return ERROR_DIAGNOSTICS.not_found;

  const messages = causalMessages(cause);
  if (
    hasErrorCode(cause, "EACCES") ||
    hasErrorCode(cause, "EPERM") ||
    matches(messages, /\b(?:eacces|eperm|permission denied)\b/)
  ) {
    return ERROR_DIAGNOSTICS.permission_denied;
  }
  if (matches(messages, /\bfsync\b/)) return ERROR_DIAGNOSTICS.fsync_failed;
  if (matches(messages, /\brename\b/)) return ERROR_DIAGNOSTICS.rename_failed;
  if (matches(messages, /\bwrite\b/)) return ERROR_DIAGNOSTICS.write_failed;
  if (
    matches(
      messages,
      /\b(?:malformed|invalid)\b.*\bsettings\b|\bsettings\b.*\b(?:malformed|invalid|expected)\b|\b(?:json|parse)\b.*\bsettings\b/,
    )
  ) {
    return ERROR_DIAGNOSTICS.malformed_settings;
  }
  if (matches(messages, /\b(?:loader|load enabled pi extensions|resolve pi resources)\b/)) {
    return ERROR_DIAGNOSTICS.loader;
  }
  if (matches(messages, /\b(?:validation|expected)\b/)) return ERROR_DIAGNOSTICS.validation;
  return ERROR_DIAGNOSTICS.unknown;
}

function causalMessages(cause: unknown): string[] {
  const messages: string[] = [];
  let current = cause;
  for (let depth = 0; depth < 4 && current instanceof Error; depth += 1) {
    messages.push(current.message.slice(0, MAX_CAUSAL_MESSAGE_CHARS).toLowerCase());
    current = current.cause;
  }
  return messages;
}

function hasErrorCode(cause: unknown, expected: "EACCES" | "EPERM"): boolean {
  let current = cause;
  for (let depth = 0; depth < 4 && current instanceof Error; depth += 1) {
    const code = (current as Error & { code?: unknown }).code;
    if (code === expected) return true;
    current = current.cause;
  }
  return false;
}

function matches(messages: string[], pattern: RegExp): boolean {
  return messages.some((message) => pattern.test(message));
}
