# Usage

Shows what is left of each model provider's usage limits in Pi Roam, how fast you use them, and when they reset.

In development: it reads no provider by itself yet. Each comes with a reporter, from this plugin later or from another one.

## What it shows

One row in the coding sidebar, below Search: the limit that runs out first. That is one you use faster than its time passes, or else the one with the least left. With nothing to say there is no row. It opens the page, which is also among the apps in **Switch app**.

The page has every provider you manage, each with its limits, its balance or a note:

- **The bar** is what is left. **The mark on it** is an even pace: what would be left at a steady use.
- **Ahead of pace**, **On pace** or **Behind pace** is what is left over the time that is left: above 1.2, between, below 0.8. Behind pace, it also says how much you can use until the reset.
- Where nothing can be read, it says why: no reporter, no sign-in, another address, an unknown one, or a failed try.
- After a failed try the last reading stays for a day, with its time, but only while the sign-in is the one it was read with. Where that can't be told, as for a plan sign-in without a network, none shows. A plan sign-in that was renewed counts as another one.
- A provider on this computer or in its network has no limit and is asked for nothing. Only its address decides that, so a proxy to a provider with limits looks like one, too.

A reading is kept for a minute, in memory only. So for up to a minute after somebody signs in with another account, the page may still show the numbers of the one before.

## Who sees it

People who may manage the provider in Pi Roam, asked of Pi Roam at every request: whoever signed in to it, and the Admins of its place. Viewers, Editors and agents don't see it.

Pi Roam gives no sign-in outside a chat for a provider with a configuration of its own, such as each one in `models.json`. Sign in to that provider in Pi Roam itself to see its usage.

A sign-in is asked for each time and kept nowhere; a digest of it, with a key made anew at each start, tells it from the next one. A reporter doesn't get it, only a function that makes requests with it. It isn't used at all for a provider that is set to another address than its own, or whose address Pi Roam doesn't say. What a reporter throws is never shown or logged, and an answer with the key in it is refused.

Asking for a plan sign-in can renew it. When a renewal fails, Pi Roam can't tell a missing network from a refusal: it says "sign in again" and refuses chats for two minutes. So the servers that renew it are first asked, without the sign-in, whether they are there, and if one isn't, nothing is renewed. A network that goes in the moment between can still do it. A provider that says "sign in again" is tried again every five minutes while somebody looks, so a sign-in that is good after all comes back by itself.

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
        if (!response.ok) throw new Error("no usage");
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
| `request(target, init)` | Asks with the sign-in put on, and answers a `Response`. `target` is a path on the server this provider is set to, or a whole address there. HTTPS only, no redirects, at most 256 KiB. `init` may have `method` (`GET` or `POST`), `headers`, `body` and `keyHeader`: the header that takes the key as it is, such as `"x-api-key"`, instead of `authorization` with `Bearer` |
| `host` | Which of `hosts` that server is |
| `method` | How the person signed in: `"oauth"` for a plan, `"api_key"` for a key |
| `signal` | Aborts after 8 seconds |

Where usage comes from another server of the provider, name it for the one it belongs to: `usageHosts: { "api.acme.example": ["usage.acme.example"] }`. `request` then takes its whole address, too.

It answers at least one of these, and nothing else:

| Field | What |
|---|---|
| `windows` | At most 12 limits: `key`, `title`, `usedPercent` from 0 to 100, `seconds` (its length) and `resetAt` (seconds since 1970), each of these two or `null` |
| `balance` | `{ amount, currency }`, the currency as in `"USD"` |
| `note` | One line of plain text, at most 200 characters |

One provider is read once at a time. The first plugin by name keeps a type. The types are in `contract.server.ts`.

That a reporter doesn't get the key guards against its mistakes, not against its maker: a reporter is code on your server, and every Pi Roam plugin there can ask for your sign-ins. Install only one you trust.
