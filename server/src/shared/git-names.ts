/**
 * Git's listings with `-z`: every name whole, where the plain form puts quotes around one with a
 * space or a letter outside ASCII, and a rename's old name in a field of its own.
 */

/** `--name-status -z`: `status` is a letter, with a score after `R` and `C`. */
export function parseNameStatus(
  out: string,
): Array<{ status: string; path: string; previous?: string }> {
  const words = out.split("\0");
  const changes = [];
  for (let at = 0; words[at];) {
    const status = words[at++] ?? "";
    const previous = /^[RC]/.test(status) ? words[at++] : undefined;
    changes.push({ status, path: words[at++] ?? "", ...(previous ? { previous } : {}) });
  }
  return changes;
}

/** `--numstat -z`, by the name after a rename; null counts for a binary file. */
export function parseNumstat(
  out: string,
): Map<string, { added: number | null; removed: number | null }> {
  const words = out.split("\0");
  const counts = new Map<string, { added: number | null; removed: number | null }>();
  const count = (word: string | undefined): number | null => (word === "-" ? null : Number(word));
  for (let at = 0; words[at]; at += 1) {
    const [added, removed, ...name] = (words[at] ?? "").split("\t");
    let path = name.join("\t");
    // A rename leaves its place empty: the old name and the new one follow.
    if (!path) path = words[(at += 2)] ?? "";
    counts.set(path, { added: count(added), removed: count(removed) });
  }
  return counts;
}
