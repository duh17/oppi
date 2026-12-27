# Provider quotas

> **With an Oppi server.** On Pi Roam: [what the app shows](../pi-extensions/oppi-roam/docs/plugins.md#say-what-is-left-of-the-model-limits).

Oppi shows how much of each model provider's usage window remains, and whether you are spending it faster than the window allows.

## Where to look

- **App:** **Providers** (in the server switcher's menu and in Server Settings) shows every window, and a line for each connected provider whose usage is loading, missing, or failed. The model picker shows the tightest window: one behind pace first, otherwise the one with the least left.
- **CLI:** `oppi quota` and `oppi models`.

A Pi extension can add a provider ([Provider quota](extensions/index.md#provider-quota)).

## Read the bar

| Signal | Meaning | Shown as |
|---|---|---|
| Remaining | How much of the window is left | `% left` and the bar's fill |
| Even pace | How much would be left at a steady spend | A tick on the bar |
| Pace | Remaining quota against remaining time | A label such as `Ahead of pace`, and the bar's color |

Fill past the tick means more quota remains than time. Fill short of it means the quota runs out before the reset at your average rate so far.

| Pace | Supply | Color |
|---|---|---|
| **Ahead of pace** | Above 1.20 | Green |
| **On pace** | 0.80 to 1.20 | Blue |
| **Behind pace** | Below 0.80 | Orange, or red with 20% or less left |

Behind pace also shows the steady spend that lasts until the reset, such as `≈1.6%/day to last until reset` (per hour for windows of a day or less). An untouched window shows no pace. Once a window's reset time passes, it shows `Reset — refreshing` until the next reading. VoiceOver reads the supply ratio too.

Supply is the fraction of quota left divided by the fraction of time left:

$$
\mathrm{supply} = \frac{r}{t / W}
$$

where $r$ is the remaining quota (0 to 1), $t$ the seconds until reset, and $W$ the window's length in seconds. With 2.5 hours left in a 5-hour window, 50% left is 1.00× (On pace), 65% is 1.30× (Ahead of pace), and 30% is 0.60× (Behind pace).

Pace uses only the current reading, not your spending history. Readings are cached for 60 seconds, and "Usage as of" gives the time of the oldest reading on screen.

## OpenAI

The two OpenAI providers keep separate credentials, and Oppi never sends one provider's token to the other's endpoint.

| Provider | Sign-in | Quota shown |
|---|---|---|
| `openai-codex` (legacy) | Codex OAuth | The plan's windows |
| `openai` | Sign in with ChatGPT | None, with a grey note pointing to [ChatGPT usage settings](https://chatgpt.com/settings/usage). No supported quota API exists for this sign-in. |
| `openai` | API key | None. API keys bill per token, so the row says usage needs a subscription sign-in. |

If your legacy Codex sign-in belongs to the same ChatGPT account and workspace as the ChatGPT sign-in, you can show its plan-wide usage on the `openai` row:

```bash
oppi config set providerQuotas.openaiUseCodexPlan true
oppi server restart
```

Oppi does not check that the two sign-ins match, so turn the setting off if they stop matching. The row is labelled `OpenAI (ChatGPT plan via legacy Codex)`.

## OpenRouter

With an OpenRouter key, the server asks `openrouter.ai` with that key, and nobody else:

| Shown | When | Asked |
|---|---|---|
| What is left of the key's spending limit, as a daily, weekly, monthly, or lasting limit | The key has a limit | `/api/v1/key` |
| What the key spent today, this week, and this month | OpenRouter reports it | `/api/v1/key` |
| The account's credit balance | The key may read it, as a management key may; otherwise it is left out | `/api/v1/credits` |

Daily, weekly, and monthly limits start again at 00:00 UTC. A lasting limit has no reset, so it shows no pace. A key without a limit shows no bar. A key on OpenRouter's free tier is marked `Free`.
