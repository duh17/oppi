# Your plugin in the Oppi app

For authors of Pi Roam plugins: how what you make shows on an iPhone or iPad. This is not about the plugins of an Oppi server, which don't load in Pi Roam.

**You often need to do nothing.** Your things stand in the app's lists under their own names, and your requests in the Inbox. The rest you add from your own plugin, by registries that you name in your code. It needs neither Oppi's code nor Oppi installed.

| You have | In the app it is | You do |
| --- | --- | --- |
| A page made for Pi Roam | That page, in the app's colors, as a web page. On by default, off with [`"pages": false`](reference.md#pi-roams-own-pages-in-the-app) in `oppi.mobile.json`; else a line that says to open it on the computer | Nothing. [Tune it](#a-page-in-the-apps-look) |
| A thing that is a text, a table, a picture, a file | The app's own reader, native | One line: [`displays`](#show-your-plugins-things-natively) |
| A list, a status, a count | A native page, pill or sidebar row | [`views`](#add-a-view-to-the-app) |
| Something that belongs behind a chat's **+** | An entry there that opens your thing | [`chat-offers`](#offer-something-in-a-chat) |
| Messages or questions of your own | With your name and icon | [`senders`](#name-who-your-plugins-messages-are-from), [`askers`](#say-who-asks) |
| Schedules, saved agents, model limits | The app's own screens for them | [`routes`](#give-the-apps-screens-your-plugins-data), [`agents`](#saved-agents), [limits](#say-what-is-left-of-the-model-limits) |

**A page made for Pi Roam is shown as a page.** The app doesn't turn your React components into native ones. If you want a list to look and scroll like the app's own, describe it with `views`.

**`views` is version 1 and stays small.** It shows lists, values, text and counts that lead somewhere. It has no switches, forms, swipes or actions. For more than that, use your page.

A small plugin to copy: [example-recipes](https://github.com/duh17/oppi/tree/main/pi-extensions/example-recipes).

## How the app shows a thing

A thing of your plugin is shown at the first of these that fits:

1. **A file** in the app's reader, when a display names its content. At most 20 MB.
2. **A native page** of labelled values, when a display lists them.
3. **Its own Pi Roam page**, on by default (off with `"pages": false` in `oppi.mobile.json`): alone and [in the app's look](#a-page-in-the-apps-look), on iOS 26.2 or newer.
4. **A line** that says to open it on the computer.

Things are held by their kind's name, never by an imported contract, so a plugin can be installed, change or go while a phone is connected. When a change takes away what a display reads, the thing goes a step down.

## What you can rely on

The registries `displays`, `views`, `routes` and `senders` keep working as they are described below, in their version 1, and so does `requireAllowed`, which your routes are given. `askers`, `agents`, `chat-offers` and `page-parts` may still change, and so may the objects `chats` and `mcp-views`. Every other registry of `oppi.mobile` is this plugin's own and changes without notice.

## Show your plugin's things natively

Contribute to the registry `oppi.mobile.displays`. Your plugin needs neither Oppi's code nor Oppi installed: without it, Pi Roam notes in its log that nobody declares the registry, and everything else works.

```ts
const OppiDisplays = plugin("oppi.mobile").registry<readonly object[], unknown>("displays", { version: 1 });
self.contribute(OppiDisplays, [{ kind: "acme.recipes.recipe", symbol: "book", file: { extension: "md", from: "text" } }]);
```

`from` is a state member, or a method taking `{}` (with `follow`, the state member that changes with it), then fields: `readText.markdown`. It gives text or bytes, within 5 seconds. `extension` is up to 16 lowercase letters and digits. Instead of `file`, `rows: [{ label, from }]` makes a native page. The whole shape is `Display` in `phone/items.ts`.

## A page in the app's look

A thing without a native view shows as its own Pi Roam page: the view alone, without Pi Roam's bar. You do nothing for it. The app draws the thing's name, the way back and a menu of the commands your view handles (`useCommand`). A heading of your page with the same words as the name goes, and what you put in Pi Roam's bar (`TitleBarItem`) stands in a row above the view, as does a lost connection. Whatever is built from Pi Roam's components and tokens follows the app's colors, type, corners, light and dark. In a browser nothing changes.

- **One main button:** put `data-main` on it, in a view or a widget. The app shows it as its own floating button, with the same words, and presses yours. While a sheet is open, it is the button with `data-main` in the sheet, or none. A disabled one stays in the page.
- **Links:** another thing of the same place opens in the same page. A thing from anywhere else, a chat or a project is the app's to open, for you may have locked it there. This holds for every way a page can move, `navigate` and `useLinks` too. The rest of Pi Roam doesn't open there, and the page says so: home, its settings, a modal route (`?modal=`), a file.

**HTML widgets** get a base style: background, text color, type and margins. Any rule of the widget's own beats it. In the dark, a widget that sets a color or a background of its own, or draws with `canvas` or an `svg` that names neither `currentColor` nor these names, keeps the browser's light page. So for a widget that looks right in the app, tell your agent: no colors or fonts of your own, `data-main` on the one main button, and for a card or a line these names, each with a fallback for a browser: `--app-background`, `--app-surface`, `--app-text`, `--app-secondary-text`, `--app-tint`, `--app-on-tint`, `--app-fill`, `--app-separator`, `--app-corner`.

```html
<style>.card { background: var(--app-surface, Canvas); border-radius: var(--app-corner, 12px); padding: 16px }</style>
<div class="card">2 of 6 packed</div>
<button data-main>Ask what is missing</button>
```

## Add to a thing's page in the app

Pi Roam's own views, and other plugins', were made for a desktop. To help one along on the phone, contribute to the registry `oppi.mobile.page-parts` from your `web.tsx`: a component, a stylesheet and what the page shows already, for the page of one kind of thing. They are there while such a thing shows in the app's page and nowhere else, never in a browser.

```tsx
const PageParts = plugin("oppi.mobile").registry<readonly object[], unknown>("page-parts", { version: 1 });
self.contribute(PageParts, [{ kind: "acme.recipes.recipe", component: Knife, style: "[data-recipe] button { min-block-size: 44px }" }]);

function Knife({ workspace, thing, pencilOnly, onPencil, run }) {
  useEffect(() => onPencil((gesture) => void (gesture === "doubleTap" && run("acme.recipes.next-step"))), [onPencil, run]);
  return null;
}
```

- `component` is drawn above the thing's view, and may draw nothing. A command it handles (`useCommand`) stands in the app's menu; declared with `destructive: true`, which Pi Roam itself passes over, it is red there. That holds for the commands of your own views too. If it throws, it goes and the thing stays.
- `pencilOnly` is `true` when only the pen is to draw, as the person has it in iOS, `false` when a finger does too, and undefined until the app says.
- `onPencil` tells you `doubleTap`, `squeeze` and `twoFingerTap`, which iOS gives the app alone, and answers a function that ends it. Nothing happens at one unless a part does it.
- `run` runs a command of the thing's view by its id, and answers false when the view has none such now.
- `shown`, beside `component` and `style`, is a list of command ids the page has a control for in sight. The app's menu leaves them out, so nothing stands there twice. `run` still runs them.

## Offer something in a chat

In a chat, the app's "+" lists what plugins contribute to the registry `oppi.mobile.chat-offers`, from `server.ts`. A tap opens your thing in the app, as [its own page](#a-page-in-the-apps-look), so it is offered by default; with `"pages": false` in `oppi.mobile.json` nothing is offered.

```ts
const ChatOffers = plugin("oppi.mobile").registry<readonly object[], unknown>("chat-offers", { version: 1 });
self.contribute(ChatOffers, [{ id: "acme.recipes.shopping", title: "Shopping List", symbol: "cart", kind: "acme.recipes.list", open: async (session, ctx) => ({ thing: await listOf(session, ctx) }) }]);
```

`open` finds your thing in chat `session` or makes it there, with a `ctx` that acts as the phone's person, and answers its id within 15 seconds. It is called once at a time for a chat, so look for the thing before you make one, and wait until Pi Roam lists it. The words of what it throws show in the app. `kind` is the kind of what it opens: who may neither make one in the chat nor see one there isn't offered it. `id` is lowercase and your plugin's own; `symbol` is an SF Symbol.

For an example of both, look at this plugin's own [canvas](https://github.com/duh17/oppi/tree/main/pi-extensions/oppi-roam/canvas): `server.ts` offers it in a chat, and `web.tsx` adds to the page of a board.

## Add a view to the app

Describe a page once and say where it can be opened: contribute to the registry `oppi.mobile.views`. The app draws it with its own parts, and knows no plugin. As above, yours needs neither Oppi's code nor Oppi installed. One view in all five places:

```ts
const Views = plugin("oppi.mobile").registry<object, unknown>("views", { version: 1 });
self.contribute(Views, {
  id: "acme.recipes.cooked",
  title: "Recipes",
  icon: "calendar",
  places: ["chat.menu", "chat.pill", "sidebar", "project", "settings"],
  // `session` in a chat, `project` on a project's page, neither in the sidebar and the settings.
  page: async ({ session, project, page }, tell, ctx) => {
    if (page !== "list") return;
    for await (const recipes of recipesOf(session ?? project, ctx))
      tell({ title: "Recipes", sections: [{ id: "all", rows: recipes.map(({ id, name }) => ({ kind: "item", id, title: name, link: `oppi://thing/${id}` })) }] });
  },
  live: async ({ session }, tell, ctx) => {
    for await (const recipes of recipesOf(session, ctx)) tell(recipes.length ? { count: recipes.length, text: "recipes" } : null);
  },
});
```

| Place | In the app | About |
| --- | --- | --- |
| `chat.menu` | A row behind the **+** beside every chat's name (in **…** where there is no **+**), after the app's own views | `session`, and `conversation` in a subagent's chat |
| `chat.pill` | A pill above the message field, as Subagents has, with what `live` tells. Without anything to tell there is none | The same |
| `sidebar` | A row beside Inbox, Agents and Schedules, with what `live` tells | Nothing |
| `project` | A row on the page of every project, and of Global | `project` |
| `settings` | A row in the app's settings of this Pi | Nothing |

If you know Pi Roam's own page: `chat.menu` is like its `sidePart`, `chat.pill` like `composerPart`, `sidebar` like `CodingRailSections` and `settings` like `PiSettings`. These are Pi Roam's names, and no part of this promise.

A view that names both `chat.menu` and `chat.pill` stands in both. On an iPad a view opens beside the chat where there is room, on an iPhone over it.

| Field | What |
| --- | --- |
| `id` | Your plugin's name as in `plugin.json`, or one that begins with it and a dot. `oppi` and `oppi.…` are this plugin's and the app's own |
| `title` | One line, at most 40 characters, none of them hidden |
| `icon` | One of the names in Oppi's [`extension-surface-icons.ts`](https://github.com/duh17/oppi/blob/main/server/src/shared/extension-surface-icons.ts). A chat draws its icons itself, so on a pill these have one of their own and any other shows a wrench: `arrow.triangle.2.circlepath`, `bell`, `calendar`, `checkmark`, `checkmark.circle.fill`, `circle.fill`, `clock`, `doc.text`, `exclamationmark.triangle.fill`, `folder`, `globe`, `list.bullet`, `magnifyingglass`, `pencil`, `person.2`, `photo`, `terminal`, `tray`, `xmark.circle.fill` |
| `places` | Where it stands. One this Pi doesn't know is left out |
| `order` | A number: the smallest stands first. 100 without it, and then by `id`. In the sidebar the app's own have 0 to 62 |
| `size` | How wide it opens beside a chat: `narrow`, `regular` (without it) or `wide` |
| `page` | Tells a page, now and whenever it is another |
| `live` | For `chat.pill` and `sidebar`: tells `{ count, text, tone }`, now and whenever it is another, each as you like, or null for nothing. `text` is one line of at most 40 characters, `tone` is `secondary`, `accent`, `success`, `warning` or `danger`. In the sidebar a `count` stands alone at the end of the row, and VoiceOver reads both; words without one stand under the title |
| `isFor` | Whether this person has the view at all |

Contribute an array for up to eight views, and another value when they change: open apps follow, and an open page goes on as long as its own object is still among them. A wrong view is left out, the others stay, and Pi Roam says what is wrong with it.

**Who sees it.** `ctx` acts as the person whose phone it is: read with it, and you show nobody more than Pi Roam does. In a chat a view is there only for those who may read the chat, on a project's page only for those who are let in there, and both end when that does. In the sidebar and the settings it is there for everybody with a phone paired to this Pi. To hide it from somebody, in every place, answer false in `isFor`: `isFor: async (ctx) => (await mayCook(ctx))`. It is asked when an app reads what there is, and before a page or `live` runs. Answer quickly: nobody waits long, and until you answer the view isn't there. A page and `live` wait for your answer. One is kept for half a minute, and then stands until the next one comes, which open apps are told of; while a page or `live` runs you are asked again each half minute, and a no ends it. An error, or no answer within ten seconds, is a no for five minutes.

**Locks.** Behind the lock of a chat or project in the app, its view goes whole. A page in the sidebar or the settings belongs to none: there a row is held only by the lock of what its `link` opens, or of what its `home` names (`{ session, workspace }`, with a project's id as `workspace`). So give each row that tells of a chat or project one of these. What `live` tells in the sidebar is never held: put no words of a chat there.

**A page** is data in Oppi's page vocabulary: [Views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md) describes it, and `ScreenPage` in [`screens.ts`](https://github.com/duh17/oppi/blob/main/server/src/shared/types/screens.ts) has all of it. At most 200 rows in a section and 64 KB in all; for more, `more` on a section names the page the next rows are on. In a `tiles` section a link may lead to a thing, a message (`oppi://session/<id>?at=<entry>`) or a file of a chat (`oppi://file?session=<id>&path=…`). Files are read as ever: one outside the chat's folder opens by its full path for a person who has Use on the computer, and for anybody else only when [a message names it](reference.md#paths-in-messages). `page` gets `anyFile: true` where that is so; an older version of this plugin leaves it out, and there a message has to name the file for everybody. That holds also in the folders macOS guards, such as Desktop, and on other disks: the app reads a picture for its tile before anybody taps it, and macOS might ask on the computer.

- **Nothing runs that nobody sees.** `page` runs only while somebody has the page open, `live` only while a phone shows that chat or the sidebar, each once for each phone. `ctx` ends when the person leaves, when they may not read the chat or project any more, and when you contribute another object for the view. One that never changes may return after it told.
- **`page`** is `list` at first, then what your own pages name. Return without telling anything for one you don't have. `draws` has what the app draws besides what every app does, such as `cards`.
- **What the app couldn't draw isn't sent.** The page before it stays, and the log says why. When you throw, the page also stays, and yours is run again after 2 seconds, later each time. With no page yet, the app says that it can't be shown.
- Tell as often as you like: an app gets four pages a second at most, and one `live` a second, and always the last.
- **When `live` returns or throws,** what it told last stays. After an error it is run again, after 2 seconds, later each time.

**What a page may hold in version 1.** The kinds and fields named here, and nothing else. The rest is left out of the page, and Pi Roam's log tells you of each once.

| Part | Fields |
| --- | --- |
| Page | `title`, `note`, `noteCount`, `state`, `search`, `switcher`, `bar`, `sections` |
| Section | `id`, `header`, `footer`, `rows`, `collapsed`, `more`, `layout`, `card`, `menu` |
| Every row | `kind`, `id`, `fallback` |
| `item` | `title`, `titleFromLink`, `gone`, `subtitle`, `symbol`, `status`, `state`, `from`, `at`, `since`, `progress`, `detail`, `menu`, `home`, `artifacts`, and one of `push`, `link`, `url`, `place` (with `placeItem`) |
| `value`, `text` | `label`, `value`, `mono`; `text`, `style`, `mono`, `tone`, `selectable` |
| `button` | `title`, `as`, `symbol`, `disabled`, and `url`, without which there is none |
| `markdown` | `markdown` |
| `counts` | `counts`, `closed` |

A `link` opens a chat, a thing, a file, a folder, a project's sessions or Git, a web page or a view: `oppi://session`, `sessions`, `thread`, `thing`, `file`, `files`, `git`, `browser` and `panel`. Bar and menu entries lead to pages (`push`, `present`). Markdown, at most 64 KB a row, is words: a link in it does what one in a chat does, and the app asks before it pairs. So a page opens things and changes nothing: no actions, swipes, switches, fields or forms, no pairing and no request to answer, and no file by its path on the computer alone (`file`, `oppi://file?host=1`, a preview without `session`). An archived chat has no views: its page says so, and that a restore brings them.

## Give the app's screens your plugin's data

Where the app has a screen of its own for what your plugin does, serve that screen's requests: contribute to the registry `oppi.mobile.routes`. As above, your plugin needs neither Oppi's code nor Oppi installed.

```ts
const PhoneRoutes = plugin("oppi.mobile").registry<object, unknown>("routes", { version: 1 });
self.contribute(PhoneRoutes, {
  feature: "schedules",
  routes: {
    "GET /schedules": async (request, ctx) => ({ schedules: await schedulesOf(ctx) }),
    "PATCH /schedules/:id": async ({ params, json }, ctx) => change(params.id, await json(), ctx),
  },
});
```

`feature` names the part of the app to show while your routes under `/<feature>` are there: `schedules`, or `agents`, which the app then lists, shows and starts, and changes [if you serve that](#saved-agents) (`ReadOnlyAgentsCapability` in Oppi's `server/src/shared/types/capabilities.ts` has the routes). A handler gets `method`, `path`, `params`, `query`, `json()` (at most 1 MiB) and `bytes(max)`, the body as it came (at most 2 MiB), never the phone's access, and a `ctx` that acts as the phone's person and ends when the phone hangs up. It has 15 seconds. It answers plain JSON and nothing else (leave a field out rather than `undefined`, send a date as a number or text): `undefined` as the whole answer is "Not found", and the words of what it throws are shown in the app.

If a request makes a new session send the person's words to a model, call `requireAllowed(sharing, { place, model })` first, before you make anything. `sharing` is the field of that name in the body, `place` the project's id, and `model` a `ModelChoice`. It refuses when the person hasn't allowed that provider, at the address Pi Roam would use now, or may not start a session there. Let what it throws through as it is: the app then asks the person and sends the same request again.

Methods are GET, POST, PUT, PATCH and DELETE. The steps of a path are lowercase letters, digits and dashes, or a parameter, which can't be the first. Paths that begin with one of Oppi's own first steps, such as `/sessions` or `/workspaces`, are refused; `OURS` in `phone/routes.ts` lists them. When two plugins give the same route, it goes to the one whose `feature` is the path's first step, else to the first by plugin name. Pi Roam reports each route that is refused, and the others stay.

## Say what is left of the model limits

The app shows the usage limits of model providers on its Providers page and in its model picker. The numbers come from one plugin, which may be yours. The two names below belong to the contract, not to your plugin, which has a name of its own:

```ts
const usage = plugin("oppi.usage");
const Reporters = usage.registry<readonly unknown[], unknown>("reporters", { version: 1 });
const PhoneUsage = usage.remote("phone", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  methods: { read: method(obj({}), obj({ providers: arr(map(unknown())), fetchedAt: int() })) },
});

export default defineFacet((host) => {
  host.serve(Reporters, { compose: () => ({}) });
  host.serve(PhoneUsage, (_params, principal) => ({ read: async () => ({ providers: await limitsFor(principal), fetchedAt: Date.now() }) }), {
    admit: (_params, principal) => constant(principal.kind === "person" ? allow({}) : deny("limits: for people only")),
  });
});
```

Declare both to the letter: Pi Roam doesn't connect a contract that differs in anything. By the registry Oppi knows that such a plugin runs, so serve it even if it stays empty. Only one plugin can serve them: Pi Roam refuses a second.

`read` is called as the phone's person, and Oppi checks nothing more: answer only the providers they may manage. It has 15 seconds. Each of `providers` is plain JSON, and one without a field marked "always" makes the app drop the whole answer:

| Field | What |
|---|---|
| `providerId` | Always. The id of the provider's thing. Only a provider in Global shows; Oppi leaves out any other |
| `displayName`, `authenticated`, `fetchedAt` | Always. Its name, `true`, and when you read it, in milliseconds since 1970 |
| `windows` | Always, and may be empty. The limits: `key`, `title` ("Weekly"), `shortLabel` ("7d"), `usedPercent`, `remainingPercent` and `includeWeekdayInReset` always; `resetAt` (seconds since 1970) and `limitWindowSeconds`, whole numbers or `null` |
| `prepaidBalanceCents` | Money left, in US cents, a whole number |
| `note`, `error` | One line for the person: why there is no number, or that reading failed |

A window may also have `pacing`; its fields are `ProviderQuotaPacing` in Oppi's `server/src/shared/provider-quota/reading.ts`. A whole plugin that does this is in `test/plugins/limits`.

## Link to your plugin's things

`oppi://thing/<id>?server=<fingerprint>` opens thing `<id>` in the app, 1.3.0 or newer, wherever it lives now. `oppi://session/<id>?server=<fingerprint>` opens a chat, and `oppi://sessions?workspace=<id>&server=<fingerprint>` a project. The fingerprint is `identity.fingerprint` of `/server/info` (`sha256:…`, written as it is). Leave `server` out in what the app reads from this Pi, as in a page or a message: it then means this one. Put it in where the link leaves the app. You need no link of your own for the desktop: **Open in Oppi…** is there for every kind of thing.

## Name who your plugin's messages are from

A message your plugin sends into a chat shows in the app with the name it was sent under. The model reads that name too. To show another one to people alone, contribute to the registry `oppi.mobile.senders`. As above, your plugin needs neither Oppi's code nor Oppi installed.

```ts
const PhoneSenders = plugin("oppi.mobile").registry<object, unknown>("senders", { version: 1 });
self.contribute(PhoneSenders, {
  names: async ({ session, messages }, ctx) => Object.fromEntries((await reportsIn(session, messages, ctx)).map(({ id, title }) => [id, { name: title, symbol: "chart.bar" }])),
});
```

You are asked once for all of your plugin's messages when somebody opens a chat, and again for those that come later: `messages` has each one's `id` and its `text` as you sent it, never another plugin's. Pi Roam keeps no request id with a message, so tell yours apart by the session and the text. `ctx` acts as the person who reads, so answer only what they may see. The answer has a `name` by a message's `id`, and a `symbol`, the name of an SF Symbol, if you like. Leave a message out, and it keeps the name it was sent under.

Nothing else is taken from the answer, and a name is cut to one line of at most 80 characters. The plugin's title stands below it, as Pi Roam knows it, so no name passes for a person's. A name with characters nobody would see isn't taken. The chat never waits: it opens with the stored names and corrects them when you answer, within 5 seconds; the outline waits 0.3. Names aren't kept: a chat asks again each time it is opened.

A small plugin to copy that does both, a thing shown natively and a message with a name: [example-recipes](https://github.com/duh17/oppi/tree/main/pi-extensions/example-recipes).

## Say who asks

Pi Roam tells a reader of a plugin's request only that "a plugin" asks. To stand in the phone's Inbox and alerts by your own name, contribute to the registry `oppi.mobile.askers`:

```ts
const Askers = plugin("oppi.mobile").registry<object, unknown>("askers", { version: 1 });
self.contribute(Askers, { title: "Recipes", symbol: "book", asked: (request: string) => mine.has(request) });
```

`symbol` is one of the names in Oppi's `extension-surface-icons.ts`. `asked` gets a request's id, the one `raiseAsServer` gave you, and answers at once, from memory. Instead of `true` it may say more: `{ state: "failed", main: "Run again", mainSymbol: "arrow.clockwise" }`, how it stands (`failed`, `waiting` or `done`) and which choice, word for word, is the main button. Name no `main` where a yes is consent. With `chat`, a session's id, your question also stands in that chat, as its agent's own questions do, and its alert opens there: name the session whose agent wanted it asked. It must be the place you asked about or lie in it, and whoever may not open it sees the question in the Inbox alone. Without `chat` an alert opens the Inbox.

A question with choices may also give its `parts`. An app that draws cards then shows facts as rows and words that aren't yours in a card of their own, plain, never as Markdown, and folded when they are long. The buttons stand below. Any other app, and Pi Roam's own page, show the question's text:

```ts
{ parts: {
  headline: "Change the recipe “Pear cake”?",
  notes: ["Nothing changes without your yes."],
  facts: [{ label: "Oven", value: "180 °C", was: "200 °C" }, { label: "Serves", value: "8", same: true }],
  verbatim: [{ label: "The new steps, written by the agent", lines: ["Peel the pears.", "", "Bake for an hour."] }],
} }
```

All four fields have to be there, `notes`, `facts` and `verbatim` also when they are empty. `was` is how it is now, and `same` marks what stays as it is. `from` beside `lines`, a line's number from 1, says where a long text is to begin while it is folded, such as at the first line that changes; the page says so, and unfolds to all of it. The question has to begin with the headline and have each of these words and lines in it, so that no device shows another question than the rest: otherwise its text shows. Give all it says: what `parts` leave out, that page doesn't show.

If an answer makes you start a session, say so with `starts`, or it sends the person's words to a model they never allowed:

```ts
starts: async (request: string, answer: string, ctx) => (answer === "Run again" ? { place, model: { provider, model } } : undefined),
```

It is asked for every answer given on the phone to a plugin's request, right before you get it. `answer` is the choice, word for word, or what was typed. `place` is the project's id and `model` as in a `ModelChoice`. Start with that very model: only it was checked. If the person hasn't allowed its provider yet, the app asks them first and sends the answer again after a yes; until then you get none. Return `undefined` when the answer starts nothing, and for a request that isn't yours. If you throw, the answer isn't given and your words are shown.

## Saved agents

The app asks for the list with `GET /agents?draws=readOnlyAgents`. An app from before it could start these agents says nothing there and gets an empty list; your plugin isn't asked.

If a person may make and change agents in the app, serve `GET /agents/options`, `POST /agents`, `PATCH /agents/:id` and `DELETE /agents/:id` as well, and `PUT` and `DELETE /agents/:id/icon` for their pictures. `/server/info` then has `capabilities.agentEditor` (`AgentEditorCapability` in `capabilities.ts` has the shapes), and the app offers **+**, **Edit** and **Put Away**. Say in `mayMake`, `mayEdit` and `mayPutAway` what this person may do, and check it again in each route. When somebody else changed an agent first, throw an error with `code: "AGENT_VERSION_CONFLICT"` and words that say who: the app keeps what was typed and asks.

A plugin with saved agents also says which of the sessions the phone lists each one works in, and gives their pictures: contribute to the registry `oppi.mobile.agents`.

```ts
const PhoneAgents = plugin("oppi.mobile").registry<object, unknown>("agents", { version: 1 });
self.contribute(PhoneAgents, {
  sessions: async (sessions, ctx) => ({ [sessions[0]]: { agent: "gardener", icon: { kind: "image", assetId } } }),
  picture: async (assetId, ctx) => bytes,
});
```

`sessions` gets all of a list at once, as the phone's person, and has 3 seconds: the list doesn't wait, and its rows are corrected when you answer. Leave out what that person may not see. `agent` is the id under `/agents`, `icon` an emoji, a symbol or a picture. A picture is a WebP or PNG of at most 2 MB, named `ia_` and the SHA-256 of its bytes in base64url; `picture` has 5 seconds, and answers `undefined` for one that isn't there or isn't theirs. Contribute another value when names or pictures change: the app is told anew.

## Read a person's chats

The object `oppi.mobile.chats` finds, lists and reads chats, archived ones too, for a plugin on Pi Roam's server. It may still change until a plugin of yours has used it for a while. After that version 1 never changes: anything new comes as a version 2, which serves version 1 as well. Declare it again by name, as `contract.ts` has it, to the letter: Pi Roam doesn't serve one that differs, not even by an optional field. Your plugin needs neither Oppi's code nor Oppi installed. Without it nobody serves the object, so hold it with a `readyTimeout`.

```ts
const Chats = plugin("oppi.mobile").remote("chats", { version: 1, /* the rest of `Chats` in contract.ts */ });
const { found } = await host.root(async (ctx) => {
  const chats = await ctx.get(Chats, {}, { readyTimeout: 3_000 });
  const open = await chats.list({ limit: 1_000 }, ctx);
  return chats.search({ words: "wheat paste", chats: open.map(({ id }) => id) }, ctx);
}, ctx, { principal });
```

- **It answers a person alone**, with what they may read at that moment: Pi Roam is asked before the read and again after it. A chat that isn't there and one they may not read are refused in the same words. Archived chats come only to an owner of the Pi, as on the phone; anybody else gets the open ones, and nothing says that there are others.
- `list`: by when a chat was last active, the newest first; `since` and `before` go by the same time. Only what the person may read is in it, not what they merely have a role at. A thousand at most: go on with the last one's `at` as `before`. Two can have the same.
- `search`: in the `chats` you name and nowhere else. Naming one gives no right to it: those the person may not read are left out. Whole words, a phrase in quotes, `OR`. Chats with the words in their name come first, then by what was said, each by its newest message that has the words, the newest first. **What a search finds, how many and in which order goes by those chats alone**, with no score, as that would count the words of all others. So hold chats back before you ask, not from the answer: what is missing there tells what they say. The time a search takes does go by all chats. `said` is false when what was said couldn't be searched, as after an update of Pi Roam that this plugin doesn't know, or not within five seconds: then only names were. So it too can tell, very roughly, how much all chats have of the words.
- `read`: the last messages, those `around` a `message` that a search gave, or on from a `cursor`. Both are to be passed back as they came, for that chat only. When the chat was changed in between, by a restore of a backup for one, `read` says to read it again, and never gives another text.
- **`private` says what is set on the chat itself.** `unknown` is one that something else closes to agents, such as an Agent to agent of its own, or of which this can't be read: treat it as private, or ask Pi Roam about an open one. Whether a place above it is closed, ask Pi Roam. Nothing else is held back for an agent: what a person may read isn't always meant for an agent of theirs, and that is yours to decide.
- **The text is as it was stored.** With `tools` that has what tools gave, which can hold secrets. If you pass it to a model, it goes to that model's provider.
- **Bounds:** one call of a person's at a time, whoever calls. Half a minute, twelve words, 10,000 chats to look in, 100 found, 100 messages and some 60,000 characters at most. The files are read in a process of its own, apart from the phone's, which is ended when it takes too long or your caller is gone. No session is woken.

## Show the views of MCP servers elsewhere

The object `oppi.mobile.mcp-views` gives a chat's [views of MCP servers](reference.md#views-of-mcp-servers) to another plugin's page or server code, for a person who may read the chat: `views`, live, each with the id of its call, and none while the owner has them [turned off](reference.md#views-of-mcp-servers); `open`, what a view starts from; and `ask`, for one JSON-RPC request of a view, with the same answers and bounds as the app's. It may still change. Declare it again as `McpViews` in `contract.ts`, to the letter. Ask your person before a page runs, by its server and the addresses it wants, and run it in a sandbox of its own.
