// Free of Node imports: the device runtime bundle reads model ids with it too.

/** `provider/modelId` split at its first slash; undefined when either side is empty. */
export function splitCanonicalModelId(
  id: string,
): { provider: string; modelId: string } | undefined {
  const slash = id.indexOf("/");
  if (slash <= 0 || slash === id.length - 1) return undefined;
  return { provider: id.substring(0, slash), modelId: id.substring(slash + 1) };
}
