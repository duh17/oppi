// How Pi Roam 1.12.0 makes a search index of 1.11's into its own, copied from its source (`plugins/search/database.ts` and
// `message-query.ts` of https://github.com/earendil-works/pi at v1.12.0, MIT License, Copyright (c) 2026 Earendil Inc., see
// THIRD_PARTY_NOTICES.md), so that a test on an older Pi Roam has such an index. Not to be changed with our own code.

import { DatabaseSync } from "node:sqlite";

const CJK = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\u30fc\uff70]/u;
const TOKEN_BREAK = "\u001f";
const GAP_TOKEN = "\ue000gap\ue000";
const BESIDE_CJK = new RegExp(`(?<=${CJK.source})(?=[\\p{L}\\p{N}])|(?<=[\\p{L}\\p{N}\\p{M}])(?=${CJK.source})`, "gu");
const BEFORE_GAP = new RegExp(`(?<=${CJK.source})(?=\\p{M}*[^\\p{L}\\p{N}\\p{M}][^\\p{L}\\p{N}]*${CJK.source})`, "gu");

export function splitCjk(text: string): string {
  if (!CJK.test(text)) return text;
  return text.replace(BEFORE_GAP, TOKEN_BREAK + GAP_TOKEN).replace(BESIDE_CJK, TOKEN_BREAK);
}

/** Its `splitStoredText`, for an index in version 1; one in another stays as it is. */
export function upgradeIndex(path: string): void {
  const db = new DatabaseSync(path);
  try {
    if (db.prepare("PRAGMA user_version").get()?.user_version !== 1) return;
    db.function("split_cjk", { deterministic: true }, (text) => splitCjk(text as string));
    db.exec(`
      BEGIN IMMEDIATE;
      CREATE TRIGGER messages_split AFTER UPDATE ON messages BEGIN
        INSERT INTO message_search (message_search, rowid, text) VALUES ('delete', old.rowid, old.text);
        INSERT INTO message_search (rowid, text) VALUES (new.rowid, new.text);
      END;
      UPDATE messages SET text = split_cjk(text) WHERE split_cjk(text) <> text;
      DROP TRIGGER messages_split;
      PRAGMA user_version = 2;
      COMMIT;
    `);
  } finally {
    db.close();
  }
}
