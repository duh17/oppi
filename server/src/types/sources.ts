// Data sources on the wire (`GET /data-sources`, `GET /data-sources/{source}/{file}`). The
// grammar, limits, error codes and reason templates are `protocol/live-documents.json`.

/**
 * What a data source answers: rows, as CSV with its declared columns; one GeoJSON document; or
 * one audio track, a file on the server the app plays in byte ranges.
 */
export type DataSourceKind = "rows" | "geojson" | "audio";

/** One data source as `GET /data-sources` lists it. */
export interface SourceDescription {
  /** `<source>/<dataset>`: `metrics/series`. */
  name: string;
  kind: DataSourceKind;
  description: string;
  /** The JSON Schema of its parameters: an object of optional scalars and lists. */
  params: Record<string, unknown>;
  /** Column name → what it holds, in CSV header order; empty for a map or a track. */
  columns: Record<string, string>;
  /** The extension whose switch turns it off (`oppi extensions disable <name>`). */
  extension: string;
}

export interface SourceListResponse {
  dataSources: SourceDescription[];
}

export type SourceErrorCode =
  | "unknown_data_source"
  | "invalid_param"
  | "wrong_format"
  | "refused"
  | "too_large"
  | "timeout"
  | "failed"
  | "busy";

/** A read that did not answer rows: the words a block shows in place of its chart. */
export interface SourceErrorBody {
  error: {
    code: SourceErrorCode;
    message: string;
    /** The parameter at fault, for `invalid_param`. */
    param?: string;
  };
}
