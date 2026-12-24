// Why there is no number for "Sign in with ChatGPT"; the server's `openai` adapter says where that comes from.

export const OPENAI_CHATGPT_USAGE_URL = "https://chatgpt.com/settings/usage";

export const CHATGPT_QUOTA_UNAVAILABLE =
  `ChatGPT plan usage is unavailable: no supported quota API was identified for Sign in with ChatGPT. ` +
  `Check ${OPENAI_CHATGPT_USAGE_URL}.`;
