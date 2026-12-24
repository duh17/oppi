# Usage

Shows what is left of your AI plans' usage limits in Pi Roam, how fast you use them, and when they reset.

Pictures: [the page](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-usage/pictures/usage.png), [the sidebar](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-usage/pictures/sidebar.png).

## What you need

- Pi Roam 1.10 or newer, running.
- A sign-in in Pi Roam to one of [these providers](#which-providers-it-reads).
- To see it on an iPhone or iPad as well: the Oppi app and the plugin [`oppi-roam`](https://www.npmjs.com/package/oppi-roam).

## Install

```sh
pi-roam plugin install npm:oppi-usage
```

If it answers "npm isn't available to this Pi", your Pi Roam was installed without npm. Take the download instead: [its commands](https://github.com/duh17/oppi/blob/main/docs/pi-roam.md#when-pi-roam-has-no-npm).

**First step:** open Pi Roam in your browser and choose **Usage** in **Switch app**.

**It works when** the page lists your providers, each with a bar for every limit or the reason why there is none. The limit that runs out first also stands in the sidebar, below Search.

## Settings

There are none. It reads the providers you are signed in to in Pi Roam.

## Remove

```sh
pi-roam plugin remove npm:oppi-usage
```

Nothing stays behind: readings are kept in memory only. Your sign-ins are Pi Roam's own and stay.

## Which providers it reads

| Provider | Shows | Asked |
|---|---|---|
| OpenAI Codex | 5-hour and weekly limits, the plan, credits | `chatgpt.com` |
| OpenRouter | The key's limit, what it spent; the balance, for a key that manages the account | `openrouter.ai` |
| xAI, signed in with a plan | The weekly or monthly limit, the plan, a prepaid balance | `cli-chat-proxy.grok.com` |
| OpenCode Go | 5-hour, weekly and monthly limits | `opencode.ai` |
| OpenAI, signed in with ChatGPT | Why there is no number: OpenAI offers no way to read it | Nothing |

xAI and OpenAI signed in with a key are paid as they are used, and the page says so. Any other provider, Anthropic's Claude plans among them, is listed with the note that its usage can't be read yet. Another plugin can [add a provider](#add-a-provider).

## What it shows

One row in the coding sidebar, below Search: the limit that runs out first. That is one you use faster than its time passes, or else the one with the least left. With nothing to say there is no row. It opens the page, which is also among the apps in **Switch app**.

The page has every provider you manage, each with its limits, its balance or a note:

- **The bar** is what is left. **The mark on it** is an even pace: what would be left at a steady use.
- **Ahead of pace**, **On pace** or **Behind pace** is what is left over the time that is left: above 1.2, between, below 0.8. Behind pace, it also says how much you can use until the reset.
- Where nothing can be read, it says why: no reporter, no sign-in, a key where only a plan has limits, another address, an unknown one, a provider that refused, or a failed try.
- A provider that refused is asked again when it says, within a minute and six hours, or after ten minutes if it says nothing. The same holds for one of its addresses while another still answers. Another sign-in is tried at once, and so is a plan sign-in that was renewed.
- After a failed try the last reading stays for a day, with its time, but only while the sign-in is the one it was read with. Where that can't be told, as for a plan sign-in without a network, none shows. A plan sign-in that was renewed counts as another one.
- A provider on this computer or in its network has no limit and is asked for nothing. Only its address decides that, so a proxy to a provider with limits looks like one, too.

A reading is kept for a minute, in memory only. So for up to a minute after somebody signs in with another account, the page may still show the numbers of the one before.

Oppi's app shows the same readings on its Providers page and in its model picker, through the plugin `oppi-roam`. Install the two in the same version, together.

## Who sees it

People who may manage the provider in Pi Roam, asked of Pi Roam at every request: whoever signed in to it, and the Admins of its place. Viewers, Editors and agents don't see it.

Pi Roam gives no sign-in outside a chat for a provider with a configuration of its own, such as each one in `models.json`. The page then has a button that opens Pi Roam's own sign-in for that provider. It makes a second provider beside the first. Chats, and a default model you have set, stay with the first one. Without a default model, new chats use the one Pi Roam lists as nearest: the one from `models.json`, or else the newer sign-in.

A sign-in is asked for each time and kept nowhere; a digest of it, with a key made anew at each start, tells it from the next one. A reporter doesn't get it, only a function that makes requests with it. It isn't used at all for a provider that is set to another address than its own, or whose address Pi Roam doesn't say. Radius and Azure are never read: Pi Roam may take their address from the server's environment and doesn't say so. What a reporter throws is never shown or logged, and an answer with the key in it is refused.

Asking for a plan sign-in can renew it. When a renewal fails, Pi Roam can't tell a missing network from a refusal: it says "sign in again" and refuses chats for two minutes. So the servers that renew it are first asked, without the sign-in, whether they are there, and if one isn't, nothing is renewed. A network that goes in the moment between can still do it. A provider that says "sign in again" is tried again after five minutes while somebody looks, then each time after twice as long, up to four hours, so a sign-in that is good after all comes back by itself.

## Add a provider

Contribute a reporter for its type in your plugin's `server.ts`:

```ts
import { defineFacet, plugin } from "@earendil-works/pi-roam/v1";

const Reporters = plugin("oppi.usage").registry<readonly unknown[], unknown>("reporters", { version: 1 });

export default defineFacet((_host, self) =>
  self.contribute(Reporters, [
    {
      providerType: "acme", // as Pi Roam names it
      hosts: ["api.acme.example"], // the provider's own servers, first the one it uses with no address set
      signInHosts: ["login.acme.example"], // where a plan sign-in is renewed; without it only keys are read
      read: async ({ request }) => {
        const response = await request("/usage");
        if (!response.ok) return { refused: response.status, retryAfter: response.headers.get("retry-after") };
        const { used, resetsAt } = await response.json();
        return { windows: [{ key: "week", title: "Weekly", usedPercent: used, seconds: 604_800, resetAt: resetsAt }] };
      },
    },
  ]),
);
```

`read` gets:

| Field | What |
|---|---|
| `request(target, init)` | Asks with the sign-in put on, and answers a `Response`. `target` is a path on the server this provider is set to, or a whole address there. HTTPS only, no redirects, at most 256 KiB. `init` may have `method` (`GET` or `POST`), `headers`, `body` `keyHeader`: the header that takes the key as it is, such as `"x-api-key"`, instead of `authorization` with `Bearer`, and `claimHeaders`: headers filled from the sign-in itself when it is a JSON Web Token, each with the way to the claim, such as `{ "x-account": ["account", "id"] }`. A claim that is missing leaves its header out |
| `host` | Which of `hosts` that server is |
| `method` | How the person signed in: `"oauth"` for a plan, `"api_key"` for a key |
| `signal` | Aborts after 8 seconds |

Where usage comes from another server of the provider, name it for the one it belongs to: `usageHosts: { "api.acme.example": ["usage.acme.example"] }`. `request` then takes its whole address, too.

Two more things a reporter may say:

- `planOnly: true`: only a plan has usage to read. A provider signed in with a key then says "pay as you go", and its key isn't used.
- `read: "…"`, one line of text instead of a function: why nobody can read this provider. Its sign-in isn't asked for.

`read` answers at least one of these, and nothing else:

| Field | What |
|---|---|
| `windows` | At most 12 limits: `key`, `title`, `usedPercent` from 0 to 100, `seconds` (its length) and `resetAt` (seconds since 1970), each of these two or `null` |
| `balance` | `{ amount, currency }`, the currency as in `"USD"` |
| `note` | One line of plain text, at most 200 characters |

When the provider gives no usage, it answers this instead, and the plugin waits before it asks again:

| Field | What |
|---|---|
| `refused` | The answer's status. The page says that the provider refused for 401, 403 and 429, and that reading failed for any other |
| `retryAfter` | The answer's `retry-after` header as it came, or `null` |

One provider is read once at a time. The first plugin by name keeps a type. The types are in `contract.server.ts`.

That a reporter doesn't get the key guards against its mistakes, not against its maker: a reporter is code on your server, and every Pi Roam plugin there can ask for your sign-ins. Install only one you trust.

## Build

`npm run build` bundles what the plugin takes from the Oppi server (`core/entry.ts`: the addresses, and the code that takes the answers apart) into `core/oppi.js`. It isn't in git; the npm package has it.
