import assert from "node:assert/strict";
import { it } from "node:test";
import { withoutData } from "../phone/cards.ts";
import { saidFrom } from "../phone/entries.ts";
import { sendFrame } from "../phone/socket.ts";
import { cut, mended } from "../phone/text.ts";

it("cuts at whole characters, as many as fit", () => {
  assert.deepEqual([cut("abc", 3), cut("abcd", 3), cut("ab😀", 3), cut("ab😀d", 4)], ["abc", "ab", "ab", "ab"]);
  const family = "👩‍👩‍👧";
  for (let max = 1; max < 12; max += 1) assert.ok(`a${family}b`.startsWith(cut(`a${family}b`, max)) && cut(`a${family}b`, max).isWellFormed(), String(max));
  // One character longer than what fits.
  for (const long of [Array(60).fill("👨").join("\u200d"), `a${"\u0301".repeat(200)}`])
    for (const max of [2, 79, 80, 81]) {
      const start = cut(long, max);
      assert.ok(start !== "" && start.length <= max && long.startsWith(start) && start.isWellFormed() && !start.endsWith("\u200d"), `${long.slice(0, 2)} ${max}`);
    }
});

it("sends no frame with half a character, and every other as it is", () => {
  const sent: string[] = [];
  const socket = { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void sent.push(words) } as never;
  const output = (text: string) => ({ type: "older", entries: [{ id: 3, model: [{ role: "toolResult", content: [{ type: "text", text }] }] }] });
  const fine = [output("😀 é \\ud83d"), output(String.raw`{"json":"in \ud83d json"}`)];
  for (const frame of [output("cut \ud83d"), output("\ude00 cut"), output("\ude00\ud83d"), ...fine]) sendFrame(socket, frame);
  assert.deepEqual(sent.map((words) => JSON.parse(words)), [output("cut \ufffd"), output("\ufffd cut"), output("\ufffd\ufffd"), ...fine]);
  assert.equal(mended(fine[0]), fine[0]);
});

// Anybody's text comes to these on the server's own thread. What took minutes at this length passes at once.
const LONG = 200_000;
it("reads any long text in a time that grows with its length alone", { timeout: 30_000 }, () => {
  const image = { type: "image" };
  const said = (text: string) => saidFrom([{ type: "text", text: "<sender/>" }, { type: "text", text }, image], { kind: "pi.harness.input", data: { author: {} } }).text;
  const lines = ["a: /", "a: ", "/", "- a: /a", " "].map((part) => `- a: /${part.repeat(LONG / part.length)}`);
  for (const line of lines) assert.equal(said(`Attached files:\n${line}.`), `Attached files:\n${line}.`);
  assert.equal(said(`Attached files:\n${"- a.txt: /a.txt\n".repeat(LONG / 16)}- b.png: /b.png`).includes("b.png"), false);

  const spaces = " ".repeat(LONG);
  assert.equal(withoutData(`Done:${spaces}{"a":1}`), "Done");
  assert.equal(withoutData(`Done${": ".repeat(LONG / 2)}[${spaces}{"a":1}]`), "Done");
  for (const text of [`${'{"a":'.repeat(LONG / 5)}}`, `${"{".repeat(LONG)}}`, `${"[ ".repeat(LONG / 2)}{]`, `${spaces}x ${spaces}}`]) assert.equal(withoutData(text), text);
});

it("cuts data off a plugin's words, and nothing else", () => {
  for (const [text, words] of [
    ['Moved: {"chat":{"id":"{x"}}', "Moved"],
    ['Two\n[ {"a":1}, {"b":2} ]\n', "Two"],
    ['Use {a} or {b}: {"c":3}', "Use {a} or {b}"],
    ['{"a":1}', ""],
  ] as const) assert.equal(withoutData(text), words);
  for (const text of ["See {a} and [1]", 'He {"a":1} said', "{", "}", ""]) assert.equal(withoutData(text), text);
});
