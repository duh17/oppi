import { HttpStatusError } from "../shared/http-status-error.js";
import type { ProviderSignInPresentation } from "../shared/provider-sign-in-presentation.js";
import type { ModelDestination } from "../shared/types/protocol.js";

export type ProviderAuthLaunchMode = "server_browser" | "phone_browser" | "none";

export type ProviderAuthFlowType = "oauth_callback" | "device_code" | "oauth";

export type ProviderAuthFlowStatus =
  | "pending"
  | "awaiting_external"
  | "awaiting_prompt"
  | "awaiting_manual_code"
  | "completed"
  | "failed"
  | "cancelled"
  | "expired";

export interface ProviderAuthInfo {
  url: string;
  instructions?: string;
}

export interface ProviderAuthPromptOption {
  id: string;
  label: string;
}

export interface ProviderAuthPrompt {
  message: string;
  /** Which question this is, from a host with `capabilities.providerSignIn`: its answer names it. */
  id?: string;
  /** The answer is a key or another secret: the client masks it. Only from such a host. */
  secret?: boolean;
  placeholder?: string;
  allowEmpty?: boolean;
  options?: ProviderAuthPromptOption[];
}

export interface ProviderAuthFlowSnapshot {
  flowId: string;
  providerId: string;
  flowType: ProviderAuthFlowType;
  launchMode: ProviderAuthLaunchMode;
  status: ProviderAuthFlowStatus;
  auth?: ProviderAuthInfo;
  prompt?: ProviderAuthPrompt;
  lastProgress?: string;
  error?: string;
  createdAt: number;
  updatedAt: number;
  expiresAt: number;
}

export interface ProviderAuthOAuthCapabilities {
  flowType: ProviderAuthFlowType;
  supportsServerBrowserLaunch: boolean;
  supportsPhoneBrowserLaunch: boolean;
  supportsManualCodeInput: boolean;
  mayPromptForInput: boolean;
  presentation?: ProviderSignInPresentation;
}

export interface ProviderAuthProviderInfo {
  id: string;
  name: string;
  supportsApiKey: boolean;
  oauth?: ProviderAuthOAuthCapabilities;
  destination?: ModelDestination;
}

/**
 * Where Pi finds a provider's key when no stored credential (`auth.json`) holds it, as Pi's
 * `ModelRuntime.getProviderAuthStatus` reports it: a literal `apiKey` in `models.json`, a
 * `!command` there, an environment variable (named by `models.json` or the provider's own), or
 * the extension that registered the provider. A stored credential overrides every one of these.
 */
export type ProviderConfiguredAuthSource =
  "models_json" | "models_json_command" | "environment" | "extension";

export interface ProviderConfiguredAuth {
  source: ProviderConfiguredAuthSource;
  /**
   * What Pi names the source by, never a value: the environment variable (`OMLX_API_KEY`), or for
   * a built-in provider's own credential chain Pi's description of it (`ECS task role`).
   */
  label?: string;
}

/** Probes configured providers' own endpoints for `GET /provider-auth/status?endpoints=1`. */
export interface ProviderEndpointProbing {
  /** The provider's endpoint status, or undefined for a provider that is not probed. */
  status(providerId: string): Promise<ProviderEndpointStatus | undefined>;
  /** Forgets every result, and drops probes still running, after a credential change. */
  invalidate(): void;
}

/**
 * The answer of a provider's own OpenAI-compatible endpoint to `GET <baseUrl>/models` with its
 * configured key, for a provider whose `baseUrl` is not its built-in one, when the status read asks
 * for it (`?endpoints=1`). `checking` while the first probe has not answered yet; ask again for its
 * result.
 */
export interface ProviderEndpointStatus {
  state: "checking" | "running" | "error" | "unreachable";
  /** Models the endpoint lists (`running`). */
  modelCount?: number;
  /** Ids the endpoint lists that the provider's configured models lack (`running`), at most 20. */
  unlistedModelIds?: string[];
  /** HTTP status of an answer that was not a model list (`error`). */
  httpStatus?: number;
  /** Epoch ms of the probe this reports; absent while `checking`. */
  checkedAt?: number;
}

/** What a connected provider offers on this server, as a tag the app shows as sent. */
export type ProviderCapabilityKind = "chat" | "image" | "classifier" | "voice";

export interface ProviderCapabilityTag {
  kind: ProviderCapabilityKind;
  /** Display label ("Chat", "Voice"). */
  label: string;
}

/**
 * A voice service on the server's own machine (Yuwp, Fish Realtime, a local OpenAI-compatible
 * speech server), from voice backend health entries whose target is loopback. Display data only.
 */
export interface ProviderLocalService {
  /** Stable key: the service's origin. */
  id: string;
  /** Display name ("Yuwp"). */
  name: string;
  /** Its worst feature's `VoiceBackendState` (`ready`, `checking`, `unreachable`, …). */
  state: string;
  /** Display labels of the voice features it serves ("Dictation", "Read aloud", "Live Voice"). */
  serves: string[];
  /** Why a feature it serves is not ready, or its last failed request. */
  detail?: string;
  capabilities: ProviderCapabilityTag[];
}

/** What runs on the server's own machine: loopback providers and local voice services. */
export interface ProviderLocalSection {
  /** Section title ("On this Mac"). */
  title: string;
  services: ProviderLocalService[];
}

/** A place of a host with `capabilities.places`, by its id, and what people call it. */
export interface ProviderPlace {
  id: string;
  title: string;
}

/**
 * What a signed sign-in is for (`capabilities.providerSignIn`), as the host says it: the client shows `place` and
 * `address` before it starts, and sends and signs all of it.
 */
export interface ProviderSignInTarget {
  /** Where the provider is, or will be. */
  place: ProviderPlace;
  /** What the host calls providers of this sort. It means nothing to a client. */
  kind: string;
  /** The provider to sign in to again; absent: a new one is made. */
  thing?: string;
  /** Where its requests go, when that isn't the provider's own address. */
  address?: string;
}

/** What Add Provider offers on a host with `capabilities.providerSignIn`, for a new provider in `place`. */
export interface ProviderAdding {
  place: ProviderPlace;
  providers: ProviderAuthProviderStatus[];
}

/**
 * `GET /provider-auth/status`. A full Oppi server adds `local` and each provider's `capabilities`
 * and `suggested`; older servers and hosts that are not full Oppi servers leave them out, and the
 * app hides what is absent.
 */
export interface ProviderAuthStatusResponse {
  providers: ProviderAuthProviderStatus[];
  local?: ProviderLocalSection;
  /** Absent: Add Provider offers the `providers` that aren't connected, or this person may add none here. */
  adding?: ProviderAdding;
}

export interface ProviderAuthProviderStatus extends ProviderAuthProviderInfo {
  authenticated: boolean;
  credentialType?: "oauth" | "api_key";
  expiresAt?: number;
  maskedKey?: string;
  /** Present when the key Pi uses comes from configuration, not a stored credential. */
  configuredAuth?: ProviderConfiguredAuth;
  /**
   * Present for a configured provider with a custom OpenAI-compatible `baseUrl`, when the read asked
   * for endpoints and resolving the provider's key and headers runs no `!command`.
   */
  endpointStatus?: ProviderEndpointStatus;
  /** What a connected provider offers here, in display order. Absent for one not connected. */
  capabilities?: ProviderCapabilityTag[];
  /** One of the few providers Add Provider suggests first. */
  suggested?: boolean;
  /** What a sign-in here is for, on a host with `capabilities.providerSignIn`; absent where this person may not sign in. */
  signIn?: ProviderSignInTarget;
  /** Its sign-in stopped working: it needs a new one. */
  needsSignIn?: boolean;
  /** Why this person can't sign in to it from here and where they can, in a whole sentence. Beside it there is no `signIn`. */
  signInNote?: string;
}

export function isTerminalProviderAuthStatus(status: ProviderAuthFlowStatus): boolean {
  return (
    status === "completed" || status === "failed" || status === "cancelled" || status === "expired"
  );
}

export class ProviderAuthError extends HttpStatusError {}
