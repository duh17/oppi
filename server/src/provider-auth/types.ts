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

export interface ProviderAuthProviderStatus extends ProviderAuthProviderInfo {
  authenticated: boolean;
  credentialType?: "oauth" | "api_key";
  expiresAt?: number;
  maskedKey?: string;
}

export function isTerminalProviderAuthStatus(status: ProviderAuthFlowStatus): boolean {
  return (
    status === "completed" || status === "failed" || status === "cancelled" || status === "expired"
  );
}

export class ProviderAuthError extends HttpStatusError {}
