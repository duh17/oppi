# example-groups

An example Oppi plugin that does not ship with the server. It keeps places (web pages, files) in groups, and shows them on a sidebar page, **Groups**, and as a chat view by every durable chat's composer. It shows every part of a view page's [collections](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#collections):

- a switcher of segments (**All**, **Work**, **Reading**), each a page of its own;
- each group a section with its own layout, tiles or rows, that folds from its heading (the app keeps the fold on each device);
- a group's `⋯` menu: **Rename…** (a form), **Layout ▸ Tiles / Rows**, **Move Up**, **Move Down**, **Delete Group**;
- a place's context menu: **Move to ▸** each group, the current one checked, and **Remove**, also its swipe;
- **Edit**, which drags places within a group and between groups, and sends the new order once on **Done**;
- in a chat, that chat itself first, drawn as its session card.

Its state is one [server document](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#state-for-the-whole-server), `<dataDir>/plugins/example-groups/example.groups.json`: both views, every device and the command line change the same groups, and every open page redraws.

## Run it

```bash
cp -R server/plugins/example-groups ~/.pi/agent/plugins/
oppi extensions reload
oppi view show example-groups
```

The chat view needs a durable session (**Server Settings → Durable Sessions**). The README and `server.ts` show up as tiles while the folder sits under your home folder, where a pin may point.

## Script it

```bash
oppi view show example-groups --json                       # every id and menu entry's values
oppi view run example-groups move --row p-swift group=g-docs
oppi view run example-groups layout --section g-reading layout=tiles
oppi view run example-groups reorder --order '[{"section":"g-docs","items":["p-collection","p-hig"]}]'
```

## Copy it

To start your own plugin from this one, rename the package, the view ids and the document's `kind`.
