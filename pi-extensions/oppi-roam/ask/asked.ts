// Whether a list of Roam's requests holds a question of ours, open or settled.

import { Ask } from "./contract.ts";

/** `page` reads one page of the open or the closed ones, after the one before. */
export async function askedOurs<After extends string>(page: (args: { closed: boolean; limit: number; after?: After }) => Promise<{ readonly rows: readonly { readonly type: string }[]; readonly next?: After | undefined }>): Promise<boolean> {
  for (const closed of [false, true])
    for (let after: After | undefined; ; ) {
      const { rows, next } = await page({ closed, limit: 100, ...(after === undefined ? {} : { after }) });
      if (rows.some(({ type }) => type === Ask.name)) return true;
      if ((after = next) === undefined) break;
    }
  return false;
}
