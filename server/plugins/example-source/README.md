# example-source

An example Oppi plugin that ships with the server, turned off. It adds two [live-document sources](../../../docs/extensions/sources.md) and no tool:

- `example/waves`: rows. A made-up daily wave and its trend over a `range` (default `24h`, at most `90d`), one row per `period` (`auto`, `5m`, `1h`, `1d`), laid over now by `shift`.
- `example/places`: a map. Up to `limit` (1–5) capitals as GeoJSON points.

## Turn it on

```bash
oppi extensions enable example-source
bun scripts/vega-lite/check-view.ts --sources     # from an Oppi checkout: what the server offers
```

Then chart it in a note:

````markdown
```vega-lite
{"data": {"url": "source:example/waves.csv?range=7d"}, "mark": "line",
 "encoding": {"x": {"field": "t", "type": "temporal"}, "y": {"field": "wave", "type": "quantitative"}}}
```
````

`oppi extensions disable example-source` turns it off again; its sources then answer "no source".

## Copy it

Copy the folder to `~/.pi/agent/plugins/<your-name>/` and rename the package, the extension, and each source's `name`. A built-in keeps its names even while it is off, so a copy that keeps them fails to load. See [Sources](../../../docs/extensions/sources.md).
