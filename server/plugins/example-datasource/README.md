# example-datasource

An example Oppi plugin that ships with the server, turned off. It adds three [data sources](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/data-sources.md) for live documents and no tool:

- `example/waves`: rows. A made-up daily wave and its trend over a `range` (default `24h`, at most `90d`), one row per `period` (`auto`, `5m`, `1h`, `1d`), laid over now by `shift`.
- `example/places`: a map. Up to `limit` (1–5) capitals as GeoJSON points.
- `example/tune`: audio. A minute-long music-box tune in a `key` (`a`, `c`, `e`), a WAV file it makes in the server's temporary folder the first time it is read. A note plays it with `![Tune](datasource:example/tune.audio?key=c)`.

## Turn it on

```bash
oppi extensions enable example-datasource
oppi datasource list     # what the server offers: paths, params, columns
```

Then chart it in a note:

````markdown
```vega-lite
{"data": {"url": "datasource:example/waves.csv?range=7d"}, "mark": "line",
 "encoding": {"x": {"field": "t", "type": "temporal"}, "y": {"field": "wave", "type": "quantitative"}}}
```
````

`oppi extensions disable example-datasource` turns it off again; its data sources then answer "no data source".

## Copy it

Copy the folder to `~/.pi/agent/plugins/<your-name>/` and rename the package, the extension, and each data source's `name`. A built-in keeps its names even while it is off, so a copy that keeps them fails to load. See [Data sources](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/data-sources.md).
