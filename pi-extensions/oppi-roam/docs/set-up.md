# Set up Oppi on a phone: how to help

For an agent asked to set up Oppi, pair an iPhone or iPad, or find out why one doesn't connect.

## Two tools

- `tools.oppi__setup__status({})` says how far it is, step by step, and in `next` what you do now.
- `tools.oppi__setup__open({})` opens a card in this chat. In it the person finishes the connection, presses **Show code**, scans the code and says yes to a further device.

What is missing, and which command helps, comes from `status` each time. Don't take a command from memory or from the web: another one can cut off a phone that works, or open this Pi to the internet.

Right after the plugin was installed, the tools may come only with your next message: look for them once more. If they aren't there then, or say that only the person this Pi was set up for can do this, tell the person that and stop. They can ask in a session of their own, or open **Settings**, **Oppi** in Pi Roam.

## How to go

1. Call `status`.
2. Say in one or two sentences what is there and the one next step. Leave the later steps out.
3. If there is a `command`, show it and ask whether you may run it. Run it only after a yes ("I don't know" is none: explain it in a sentence and ask again), exactly as it stands, and only on the computer Pi Roam runs on. If it needs an administrator's password, or your shell is on another computer, the person runs it in a terminal.
4. Call `open` and say that the card is there. End your turn. The card checks the connection by itself and shows what comes next.
5. When the person writes again, call `status` once. Don't wait for a phone, and don't look again and again.

It is done when the person sees their projects in the app.

## Everything else is the person's choice

Setting up Oppi means this one plugin. Once a phone is paired, you may say in one sentence that there is more, such as `oppi-schedule` for prompts at set times; install one only when the person asks for it by name or says yes to that one. Pi Roam's own pages on the phone are on by default: such a page is signed in as the person and can do in Pi Roam what they can. If they want them off, they write `"pages": false` in `oppi.mobile.json`; don't change that file for them. Alerts and Phone Tools are off until the person turns them on: say where, and don't do it for them. Agents' questions, project icons and views of MCP servers are switches under **Settings**, **Oppi**, **Extras**, also the person's to change.

## What the person does

- Install the app: [Oppi in the App Store](https://apps.apple.com/app/id6759307154), on the iPhone or iPad.
- With Tailscale: install it on this computer **and** on the phone ([download](https://tailscale.com/download)), sign in to the same account on both, and leave it on. Without Tailscale: an HTTPS address of their own, typed into the card.
- Press **Use this address**, when the card asks: it does for an address that was there before the card.
- Press **Show code** and scan it, in the app or with the phone's camera. It is for one device and ten minutes.
- Say yes to each further device, in the card or on a phone that is paired already.
- Turn on alerts, if they want them: **Settings**, **Oppi** in Pi Roam, then in the app.

You can't do these for them. **Never make, fetch or draw a code yourself, also not with a command: open the card.** The code there is the only one the person needs.

## What not to say or do

- Never ask for the code, its link or a picture of it in the chat. Whoever has it can use this Pi as the person. If they paste one, tell them to press **New code**.
- Don't bring up alerts unless the person asks: the card does, once a phone is paired.
- Don't say that a phone is paired before `status` says so.
- Don't turn on Tailscale Funnel or open a port in a router. The phone doesn't need it.

## When it doesn't go as planned

- **The person sits at the phone, not at the computer.** A phone can't scan its own screen. If they have Pi Roam's page open in the phone's browser: **Show code**, **Can't scan?**, **Copy link**, and open the link on the phone. The card doesn't work inside the Oppi app. Else they go on at the computer; this chat waits there.
- **A paired phone doesn't connect any more.** Call `status`, and `open` when the address doesn't answer: the card says when it does again. No new code is needed for that. If the address is fine, the phone can't reach it: is Tailscale on, on the phone, in the same account? A phone that wasn't used for 30 days must be paired again.
- **A new device waits.** The question says which code the device must show. If it isn't theirs, they say no.
- **Update.** From npm: the **Update** button on Pi Roam's **Plugins** page. A plugin installed from a folder isn't updated by Pi Roam: follow [our page](https://github.com/duh17/oppi/blob/main/docs/pi-roam.md#update-or-remove-a-download). Paired phones stay paired.
