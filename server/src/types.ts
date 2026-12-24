/**
 * Core types for oppi-server.
 *
 * This barrel keeps the historical `./types.js` import path stable while
 * domain-specific type definitions live under `./types/`.
 */

export * from "./shared/types.js";
export type * from "./types/workspace.js";
export type * from "./types/config.js";
export type * from "./types/review.js";
export type * from "./types/workspace-files.js";
export type * from "./types/local-sessions.js";
export type * from "./types/workspace-requests.js";
export * from "./types/telemetry.js";
export * from "./types/server-update.js";
export type * from "./types/invite.js";
export type * from "./types/mcp.js";
export type * from "./types/screens.js";
export type * from "./types/pins.js";
export type * from "./types/live-streams.js";
export type * from "./types/sources.js";
export type * from "./types/phone-tools.js";
