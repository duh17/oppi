# Provider quotas

Oppi shows how much of each model provider's usage window remains, and whether you are spending it faster than the window allows.

## Where to look

- **App:** **Model Providers** (in the server switcher's menu and in Server Settings) shows every window. The model picker shows the shortest one.
- **CLI:** `oppi quota` and `oppi models`.

A Pi extension can add a provider ([Provider quota](extensions/index.md#provider-quota)).

## Read the bar

| Signal | Meaning | Shown as |
|---|---|---|
| Remaining | How much of the window is left | `% left` and the bar's fill |
| Even pace | How much would be left at a steady spend | A tick on the bar |
| Pace | Remaining quota against remaining time | A label such as `Plenty · 1.30× supply`, and the bar's color |

Fill past the tick means more quota remains than time. Fill short of it means the quota runs out before the reset at your average rate so far.

| Pace | Supply | Color |
|---|---|---|
| **Plenty** | Above 1.20 | Green |
| **On pace** | 0.80 to 1.20 | Blue |
| **Conserve** | Below 0.80 | Orange, or red with 20% or less left |

Supply is the fraction of quota left divided by the fraction of time left:

$$
\mathrm{supply} = \frac{r}{t / W}
$$

where $r$ is the remaining quota (0 to 1), $t$ the seconds until reset, and $W$ the window's length in seconds. With 2.5 hours left in a 5-hour window, 50% left is 1.00× (On pace), 65% is 1.30× (Plenty), and 30% is 0.60× (Conserve).

Pace uses only the current reading, not your spending history. Readings are cached for 60 seconds.

## OpenAI

The two OpenAI providers keep separate credentials, and Oppi never sends one provider's token to the other's endpoint.

| Provider | Sign-in | Quota shown |
|---|---|---|
| `openai-codex` (legacy) | Codex OAuth | The plan's windows |
| `openai` | Sign in with ChatGPT | None, with a note pointing to [ChatGPT usage settings](https://chatgpt.com/settings/usage). No supported quota API exists for this sign-in. |
| `openai` | API key | None. API keys bill per token. |

If your legacy Codex sign-in belongs to the same ChatGPT account and workspace as the ChatGPT sign-in, you can show its plan-wide usage on the `openai` row:

```bash
oppi config set providerQuotas.openaiUseCodexPlan true
oppi server restart
```

Oppi does not check that the two sign-ins match, so turn the setting off if they stop matching. The row is labelled `OpenAI (ChatGPT plan via legacy Codex)`.
