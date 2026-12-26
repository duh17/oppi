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

/** The name Oppi introduces itself with in sign-in flows that ask for one (OpenAI's agent name hint). */
export const SIGN_IN_AGENT_NAME = "Oppi";

/**
 * Wording a provider's sign-in program requires of every app that offers it (OpenAI's
 * Sign in with ChatGPT UI guidelines: the action title, the plan label, the first-use notice,
 * the usage page, and the errors that mean the plan's usage limit was reached). Server-side
 * data keyed by provider id, so clients never branch on it.
 */
const SIGN_IN_PRESENTATIONS: Readonly<Record<string, ProviderSignInPresentation>> = {
  openai: {
    actionTitle: "Continue with ChatGPT",
    planLabel: "Using ChatGPT plan",
    notice: {
      title: "You're using your ChatGPT plan",
      message:
        "Requests count toward your plan's usage limits, which you can manage in ChatGPT settings.",
    },
    manageUsageUrl: "https://chatgpt.com/settings/usage",
    usageLimitErrorCodes: [
      "subscription_sharing_usage_limit_exceeded",
      "subscription_sharing_workplace_individual_usage_limit_exceeded",
    ],
  },
};

export function signInPresentationForProvider(
  providerId: string,
): ProviderSignInPresentation | undefined {
  return SIGN_IN_PRESENTATIONS[providerId];
}
