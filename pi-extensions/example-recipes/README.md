# Recipes

An example to copy: a small Pi Roam plugin whose things show natively in the Oppi app. It needs none of Oppi's code, and works the same on a Pi without Oppi.

It shows two things:

- **A kind of thing as a native page.** A recipe is a Markdown text. In the app it opens in the reader for Markdown files, and changes there when you save it on the computer.
- **A message with a name of its own.** **Cook with an agent** starts a chat and sends the recipe into it. In the app the message stands under the recipe's title, such as "Tomato soup". Pi Roam's page and the agent see the name it was sent under, "Recipes".

| File | What is in it |
| --- | --- |
| `oppi.ts` | All that is about Oppi: two registries by name, and what goes into them |
| `contract.ts` | What a recipe is, and who may do what with it |
| `server.ts` | Keeps the text, starts the chat, sends the message |
| `web.tsx` | The recipe on Pi Roam's own page |

## Copy it

Copy this folder out of the repository. Then change `acme.recipes` to a name of your own in `plugin.ts` and `plugin.json`, and `acme-recipes` in `package.json`. Do that before you use it: what a plugin has stored belongs to its name.

```sh
npm install
npm run check
```

It has no tests of its own. `pi-roam plugin new` makes a starter that has some.

## Try it on a Pi of its own

With Pi Roam on your computer, this starts a second Pi in a folder you can throw away, and installs the plugin there. Your own Pi isn't touched.

```sh
pi-roam start --dir ~/recipes-pi --port 8811
pi-roam plugin install . --dir ~/recipes-pi
```

Open the address the first command prints, make a project, and choose **New…**, then **Recipe**, in the project's menu. To cook with an agent, add a model provider and choose a model in **Session defaults**. After a change to the code, run `pi-roam apply --dir ~/recipes-pi`. To see it in the app, install [`oppi-roam`](https://www.npmjs.com/package/oppi-roam) on the same Pi and pair your phone. At the end:

```sh
pi-roam stop --dir ~/recipes-pi
rm -r ~/recipes-pi
```

## What it relies on

- **From Oppi, two registries of the plugin `oppi.mobile`, version 1:** `displays` says how a kind of thing shows, and `senders` says whose name a message carries. They are held by name. If Oppi isn't there, Pi Roam notes in its log that nobody declares them, and the plugin works all the same. Their shapes are in the [README of `oppi-roam`](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/plugins.md#show-your-plugins-things-natively).
- **From Pi Roam:** `thingServer`, `SessionWorkspace` and `SessionControl`, all public, tried with 1.10.0, 1.11.0 and 1.12.0.
