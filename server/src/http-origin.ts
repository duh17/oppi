/** The origin of an http(s) URL, without any credentials it carries; undefined for anything else. */
export function httpOrigin(endpoint: string | undefined): string | undefined {
  const trimmed = endpoint?.trim();
  if (!trimmed) return undefined;
  try {
    const url = new URL(trimmed);
    return url.protocol === "http:" || url.protocol === "https:" ? url.origin : undefined;
  } catch {
    return undefined;
  }
}

/** The scheme, host and port of an address, ws(s) too, without its credentials; undefined when invalid. */
export function serviceOrigin(address: string): string | undefined {
  try {
    const { protocol, host } = new URL(address);
    return host ? `${protocol}//${host}` : undefined;
  } catch {
    return undefined;
  }
}
