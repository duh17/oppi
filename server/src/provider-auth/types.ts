import { HttpStatusError } from "../http-status-error.js";
import type { ModelDestination } from "../types/protocol.js";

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

/**
 * Wording a provider's sign-in terms require wherever the sign-in is offered. Clients show
 * it as given and add only their own generic labels ("Got it", "Manage usage").
 */
export interface ProviderSignInPresentation {
  /** Title of the sign-in action, in place of the client's generic "Sign In". */
  actionTitle: string;
  /** Short line shown with the provider's models while it is signed in this way. */
  planLabel?: string;
  /** Shown once after the first sign-in, with the client's own "Got it" and "Manage usage". */
  notice?: { title: string; message: string };
  /** Page where the user manages the plan's usage limits. */
  manageUsageUrl?: string;
  /**
   * Error codes the provider answers with when the plan's usage limit is reached; a chat error
   * carrying one offers the usage page.
   */
  usageLimitErrorCodes?: string[];
}

export interface ProviderAuthOAuthCapabilities {
  flowType: ProviderAuthFlowType;
  supportsServerBrowserLaunch: boolean;
  supportsPhoneBrowserLaunch: boolean;
  supportsManualCodeInput: boolean;
  mayPromptForInput: boolean;
  /**
   * The host itself runs on the phone and answers the sign-in page's loopback redirect
   * (`http://127.0.0.1:…`), so a phone-browser sign-in finishes in an in-app
   * authentication session without pasting the final URL. Absent on servers.
   */
  phoneLoopbackCallback?: boolean;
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

/**
 * `GET /provider-auth/status`. A server adds `local` and each provider's `capabilities` and
 * `suggested`; older servers and the on-device host leave them out, and the app hides what is absent.
 */
export interface ProviderAuthStatusResponse {
  providers: ProviderAuthProviderStatus[];
  local?: ProviderLocalSection;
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
}

export function isTerminalProviderAuthStatus(status: ProviderAuthFlowStatus): boolean {
  return (
    status === "completed" || status === "failed" || status === "cancelled" || status === "expired"
  );
}

export class ProviderAuthError extends HttpStatusError {}
