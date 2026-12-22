# Oppi

Serves the Oppi app from Pi Roam: pair an iPhone or iPad with this Pi and use its sessions in Oppi's native chat, with no Oppi server.

Experimental and not published yet. Built against Pi Roam 1.11.0 (`@earendil-works/pi-roam`); it needs that release or newer.

## What works

- The session list, by project, updating live. Sessions in no project are under **Global**.
- Chat: live text and thinking, tool rows, steering and follow-ups, Stop, older messages, reconnecting where it was.
- Pictures and files you attach (up to 100 MB each), and pictures already in a conversation.
- New sessions, renaming, model and thinking level, compacting. Deleting a session in Oppi archives it in Pi Roam.
- The Context panel: how full the context is, what fills it, the prompt's parts and their text, tools, tokens and cost. The parts need Editor on the session, as in Pi Roam.

Not yet: push notifications, answering a question an agent asks, subagents' chats, terminals, file browsing, Git, search. The app hides or leaves empty what is not served. The list holds the 50 most recently used sessions. An answer that failed and was retried shows both attempts.

## How it works

The plugin speaks Oppi's own client protocol under `/x/oppi.mobile`, so the app needs no change. Each request acts as you, through Pi Roam's own objects, so its roles and rules decide what a phone may do. The chat frames come from the Oppi server's own code (`core/entry.ts`), bundled by `npm run build`.

A phone pairs with a one-use invite that lasts 10 minutes and proves itself with a key it never sends; its access tokens last 10 minutes. Behind it stands a Pi Roam sign-in named "Oppi · <device>". End that sign-in under **Your settings → Sign-ins and security** and the phone is unpaired and disconnected at once. A phone unused for 30 days must pair again, and so must every phone 400 days after pairing, when Pi Roam ends its sign-in. Only a paired phone gets in this way: a browser's Pi Roam sign-in is refused.

Any program running as your user on this computer can ask for an invite, as it can for Pi Roam's own owner link.

## Reach it from a phone

Phones come in by a gate of the plugin's own: port 8798 on this computer's loopback address, open once `oppi.mobile.json` names an address. It passes requests to this plugin and to nothing else in Pi Roam. The app needs an HTTPS address that leads there. With Tailscale:

```sh
tailscale serve --bg --https=8443 http://127.0.0.1:8798
```

Never point the address at Pi Roam's own port, not even at `/x/oppi.mobile` there: a path with `..` climbs out of such a mapping to Pi Roam's sign-in page. Then write `oppi.mobile.json` in the Pi's config folder (`pi-roam paths` says where); `port` moves the gate:

```json
{ "url": "https://my-mac.example.ts.net:8443" }
```

`tlsCertFingerprint` pins a self-signed certificate. The server command `oppi-pair` answers the invite link; a button for it in Pi Roam is still to come.

## Develop

```sh
npm install                  # Pi Roam and Node's types; the build and types also use ../../server's packages
npm run check                # build, types, tests
bun scripts/dev-roam.ts      # an isolated Pi Roam with a fake model; writes an invite to /tmp/oppi-roam-dev
bun scripts/dev-client.ts    # a scripted phone: pairing, chat, pictures, Stop, reconnect, unpairing
```

Run `npm run build` after changing server code that `core/entry.ts` takes.
