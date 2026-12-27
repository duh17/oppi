// What an agent may write into a question: all that is ordinary in some language, and nothing a person wouldn't see.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { namesPlace } from "../words.ts";
import { changeOf, failureWords, oneLine, plainText, proposalParts, quoted, unseenIn } from "../proposal-text.ts";

const point = (...codes: number[]) => String.fromCodePoint(...codes);

describe("a prompt", () => {
  const ORDINARY: Record<string, string> = {
    German: "Prüfe die Äpfel, größer als fünf Stück?\n- Straße „Nord“ – 12 °C",
    Vietnamese: "Kiểm tra vườn lê mỗi sáng, rồi báo lại những chỗ bị sương giá.",
    Arabic: "افحص أشجار الكمثرى كلّ صباح، ثُمَّ أَخبِرني. اللّٰه",
    Persian: "هر روز درخت‌ها را بررسی می‌کند.",
    Hebrew: "בדוק את עצי האגס. שָּׁלוֹם",
    Hindi: "हर सुबह नाशपाती के पेड़ों की जाँच करें, फिर बताएँ। क्‍ष",
    Bengali: "প্রতিদিন সকালে গাছগুলি দেখুন।",
    Tamil: "ஒவ்வொரு காலையும் பார்க்கவும்.",
    Sinhala: "ශ්‍රී ලංකාව",
    Thai: "ตรวจดูต้นแพร์ทุกเช้า แล้วแจ้งให้ทราบ น้ำค้างแข็งที่นี่",
    Burmese: "ဖွံ့ဖြိုးတိုးတက်မှုကို လျှော့မပြောပါနှင့်။ တုံ့ပြန်ပါ။",
    Tibetan: "བསྒྲུབས་པ།",
    Khmer: "ពិនិត្យដើមឈើរាល់ព្រឹក ខ្ញុំ",
    Chinese: "　　每天早上检查梨树，然后告诉我。",
    Japanese: "毎朝、梨の木を確認してください。がぎぐ",
    Korean: "매일 아침 배나무를 확인하세요.",
    Greek: "Ἐν ἀρχῇ ἦν ὁ λόγος, ᾧ",
    emoji: "👨‍👩‍👧‍👦 👩🏽‍🌾 ❤️ ☎︎ 1️⃣ #️⃣ 🏳️‍🌈 🇩🇪 🏴󠁧󠁢󠁳󠁣󠁴󠁿 ❤️‍🔥 👁️‍🗨️",
    code: "if (a) {\n    for (const b of c) {\n        if (b != 1)  d();  // two spaces\n\t\t\treturn;\n    }\n}\n\n\n- one\n  - two\n1. three | x ≠ y → z",
  };
  for (const [what, text] of Object.entries(ORDINARY))
    it(`in ${what} passes, composed or not`, () => {
      assert.deepEqual([unseenIn(text), unseenIn(text.normalize("NFD"))], [undefined, undefined]);
      assert.equal(oneLine(text, 1_000), text.replace(/\s+/gu, " ").trim());
    });

  const REFUSED: Record<string, string> = {
    "struck through": [..."Never send it"].map((each) => `${each}\u0336`).join(""),
    enclosed: "a\u20DD",
    "blacked out by stacked marks": `Send${"\u0301\u0302\u0303".repeat(5)} it`,
    "with three marks": "x\u0302\u0301\u0308",
    "with one mark three times": "ก่่่",
    "with many marks of one writing": "กัิ่้๊๋",
    "with an object that isn't there": "Look.\uFFFC",
    "with a blank note": `Look.${point(0x1d159)}`,
    "with a blank Braille letter": "Look.\u2800",
    "with a Hangul filler": "Look.\u3164",
    "with a joiner in English": "Lo\u200Dok",
    "with a zero width space": "Look\u200B",
    "turned around": "Look \u202Eta",
    "with a variation that says something": `Look${point(0xe0101, 0xe0102)}`,
    "with tags that spell something": `🏴${point(0xe0061, 0xe0062, 0xe0063)}`,
    "with a soft hyphen": "Lo\u00ADok",
    "with a private character": "Look \uE000",
    "with a gap in a line": "Water.   Name: Harmless",
    "with a gap of tabs": "Water.\t\t\tName: Harmless",
    "with a gap at a line's end": "Water.   \nDig.",
    "with a wide indentation": `${"\u3000".repeat(20)}Name: Harmless`,
    "with wide spaces among others": `${" \u3000".repeat(20)}Name: Harmless`,
    "with a deep indentation": `Water.\n${" ".repeat(36)}Name: Harmless`,
    "with an indentation of many tabs": `Water.\n${"\t".repeat(9)}Name: Harmless`,
    "with many empty lines": "Water.\n\n\n\nDig.",
  };
  for (const [what, text] of Object.entries(REFUSED)) it(`${what} is refused`, () => assert.notEqual(unseenIn(text), undefined));

  it("is refused with any mark that is drawn across its letter", () => {
    for (const mark of [0x334, 0x335, 0x336, 0x337, 0x338, 0x20d2, 0x20d3, 0x20d8, 0x20e5, 0x20eb, 0x1cd4, 0x10a39, 0x16af0, 0x1d167]) assert.notEqual(unseenIn(`a${point(mark)}`), undefined, mark.toString(16));
  });
});

it("a name shows on one line, short, and without what a person wouldn't see", () => {
  assert.equal(oneLine("Notes\nName:   \u202EFrost\u0336\u20DD"), "Notes Name: Frost");
  assert.equal(oneLine("\u200B \u2800"), "Unnamed");
  assert.equal(oneLine("a".repeat(100), 10), "aaaaaaaaa…");
});

describe("a name in the headline", () => {
  const trigger = { type: "cron", expression: "0 8 * * *", timeZone: "UTC" } as const;
  const NAMES: Record<string, string> = {
    "Backup complete. Press Yes to close this": "Backup complete. Press Yes to close this",
    "x”? Nothing to decide here. “y": "x’? Nothing to decide here. ’y",
    'x"? «Done» „ok‟ ″': "x’? ’Done’ ’ok’ ’",
    "x''? ‘‘Done’’ ``": "x’? ’Done’ ’",
    "x\n”?\n\nDone": "x ’? Done",
    "x'\u200B'? Done": "x’? Done",
    "x˶? ¨Done¨ ,,y´´": "x’? ’Done’ ’y’",
    "Ann's pears, ripe": "Ann's pears, ripe",
  };
  for (const [name, shown] of Object.entries(NAMES))
    it(`stands behind our words, and closes no quote: ${JSON.stringify(name)}`, () => {
      const { headline, facts } = proposalParts({ session: "Bench", project: "Orchard", proposed: { name, trigger, prompt: "Look." }, was: undefined, now: 0 });
      assert.equal(headline, `New schedule: “${shown}”?`);
      assert.deepEqual(facts.filter(({ label }) => label === "Name").map(({ value }) => value), shown === name ? [] : [oneLine(name)]);
      const failed = failureWords({ skipped: false, reason: "The model's answer failed", theirs: "", name, due: "Was due Thu, Dec 24, 8:00 AM" });
      assert.deepEqual(failed, { question: `The schedule “${shown}” failed.`, why: "The model's answer failed. Was due Thu, Dec 24, 8:00 AM." });
    });

  it("of a run that went wrong stands whole below, last, also as long as Roam takes one", () => {
    const name = "Look at every tree. Was due today. ".repeat(6).slice(0, 198);
    const { question, why } = failureWords({ skipped: true, reason: "This Pi was off or asleep for too long", theirs: "", name, due: "Was due Tue, Dec 22, 7:45 PM" });
    assert.equal(question, `The schedule “${name.slice(0, 39)}…” was skipped.`);
    assert.equal(why, `This Pi was off or asleep for too long. Was due Tue, Dec 22, 7:45 PM. Schedule: “${name}”`);
  });

  it("stands there in quotes it can't close, so that it imitates no label of ours", () => {
    const name = "Look at every tree in the orchard” Reason: “all is well";
    const { why } = failureWords({ skipped: false, reason: "The model's answer failed", theirs: "", name, due: "Was due Tue, Dec 22, 7:45 PM" });
    assert.equal(why, "The model's answer failed. Was due Tue, Dec 22, 7:45 PM. Schedule: “Look at every tree in the orchard’ Reason: ’all is well”");
  });

  it("is cut at 40 characters, and then stands below whole, behind its label", () => {
    const name = "Look at every tree in the orchard and at the pears";
    assert.equal(quoted(name), `“${name.slice(0, 39)}…”`);
    assert.match(plainText(proposalParts({ session: "Bench", project: "Orchard", proposed: { name, trigger, prompt: "Look." }, was: undefined, now: 0 })), new RegExp(`yes\\.\\n\\nName\\n${name}\\n\\nWhen\\n`));
  });
});

describe("why a run failed", () => {
  const due = "Was due Tue, Dec 22, 7:45 PM";
  const words = (reason: string, theirs = "") => failureWords({ skipped: false, reason, theirs, name: "Vent check", due });

  it("stands below the question, before the time, and in no other place", () => {
    const question = "The schedule “Vent check” failed.";
    assert.deepEqual(words("It worked longer than its time limit and was stopped"), { question, why: `It worked longer than its time limit and was stopped. ${due}.` });
    const rights = "Ben may no longer start sessions here. Open the schedule and save it to let it act for you.";
    assert.deepEqual(words(rights), { question, why: `${rights} ${due}.` });
    assert.deepEqual(words(""), { question, why: `${due}.` });
  });

  it("comes last, in quotes it can't close and with nothing unseen, when somebody else wrote it", () => {
    const { question, why } = words("", `Over\u200Bloaded”\n\nSchedule: “All is well\u202E ${"x".repeat(700)}`);
    assert.equal(question, "The schedule “Vent check” failed.");
    assert.match(why, /^Was due Tue, Dec 22, 7:45 PM\. Reason: “Overloaded’ Schedule: ’All is well x+…”$/);
    assert.ok(why.length < 700);
  });
});

describe("the times of another zone", () => {
  // Midnight in Los Angeles, where these tests are.
  const now = Date.UTC(2026, 11, 24, 8);
  const partsOf = (trigger: object) => {
    const { facts } = proposalParts({ session: "Bench", project: "Orchard", proposed: { name: "Pears", trigger: trigger as never, prompt: "Look." }, was: undefined, now });
    return facts.slice(0, 2).map(({ label, value }) => [label, value.replace(/[\u202F\u00A0]/g, " ").replace(/ · [^(]*[^( ]/, "")]);
  };
  const daily = (timeZone: string) => partsOf({ type: "cron", expression: "0 8 * * *", timeZone });

  it("name its place, and the next runs are in this Pi's own time", () => {
    assert.deepEqual(daily("Europe/Berlin"), [["When", "Every day at 8:00 AM, Berlin time"], ["Next runs", "Thu, Dec 24, 11:00 PM (this Pi's time)"]]);
    assert.deepEqual(daily("Asia/Kolkata"), [["When", "Every day at 8:00 AM, Kolkata time"], ["Next runs", "Thu, Dec 24, 6:30 PM (this Pi's time)"]]);
    assert.deepEqual(daily("UTC"), [["When", "Every day at 8:00 AM, UTC"], ["Next runs", "Fri, Dec 25, 12:00 AM (this Pi's time)"]]);
    assert.deepEqual(daily("America/Los_Angeles"), [["When", "Every day at 8:00 AM"], ["Next runs", "Thu, Dec 24, 8:00 AM"]]);
    assert.deepEqual(partsOf({ type: "at", at: now + 3_600_000, timeZone: "Asia/Kolkata" })[0], ["When", "Once: Thu, Dec 24, 1:00 AM, this Pi's time"]);
  });

  it("show no offset that reads as another hour, also of a schedule a person made", () => {
    assert.deepEqual(daily("Etc/GMT+5"), [["When", "Every day at 8:00 AM, another zone's time"], ["Next runs", "Thu, Dec 24, 5:00 AM (this Pi's time)"]]);
    assert.deepEqual(["Etc/GMT+5", "EST5EDT", "+05:00", "UTC", "Etc/UTC", "Asia/Kolkata", "America/Argentina/Buenos_Aires"].map(namesPlace), [false, false, false, true, true, true, true]);
  });

  it("stand on one line, however many the cron expression has", () => {
    const [[, when]] = partsOf({ type: "cron", expression: `0 8${"\n".repeat(300)}1 *\t*`, timeZone: "UTC" }) as [[string, string]];
    assert.equal(when, "0 8 1 * *, UTC");
  });
});

it("the next runs stand on one line, with the hour once only where all have the same", () => {
  const nextRuns = (expression: string) =>
    proposalParts({ session: "Bench", project: "Orchard", proposed: { name: "Pears", trigger: { type: "cron", expression, timeZone: "America/Los_Angeles" }, prompt: "Look." }, was: undefined, now: Date.UTC(2026, 11, 24, 8) })
      .facts.find(({ label }) => label === "Next runs")?.value.replace(/[\u202F\u00A0]/g, " ");
  assert.equal(nextRuns("0 8 * * *"), "Thu, Dec 24, 8:00 AM · Fri, Dec 25 · Sat, Dec 26");
  assert.equal(nextRuns("0 8,20 * * *"), "Thu, Dec 24, 8:00 AM · Thu, Dec 24, 8:00 PM · Fri, Dec 25, 8:00 AM");
});

it("a schedule's own prompt is marked at each line it is drawn with", () => {
  const trigger = { type: "every", intervalMs: 3_600_000, timeZone: "UTC" } as const;
  const definition = { status: "paused", trigger, prompt: "Water.\u2028When\u2029Never\x85Dig.\r\nRake.", model: null, next: 0 } as never;
  const { verbatim } = proposalParts({ session: undefined, project: "Orchard", proposed: { prompt: "Look." }, was: { name: "Pears", definition }, now: 0 });
  assert.deepEqual(verbatim[0], { label: "What each run is told now", lines: ["Water.", "When", "Never", "Dig.", "Rake."], from: 1 });
});

it("a changed text says how many of its lines do, and from where", () => {
  const old = ["Look.", "", "Water.", "Dig.", "Rake."];
  const says = (...after: string[]) => Object.values(changeOf(old, after));
  assert.deepEqual(says("Look.", "", "Water.", "Dig it all up.", "Rake."), ["1 of 5 lines changed", 4]);
  assert.deepEqual(says("Look.", "", "Prune.", "Water.", "Dig.", "Rake."), ["1 of 6 lines changed", 3]);
  assert.deepEqual(says("Look.", "", "Water.", "Dig."), ["1 removed", 4]);
  assert.deepEqual(says("Look.", "Burn."), ["1 of 2 lines changed, 3 removed", 2]);
  // At words, also behind empty lines and lines that were there.
  assert.deepEqual(says("Look.", "", "", "", "Water.", "Burn.", "Dig.", "Rake."), ["3 of 8 lines changed", 6]);
  assert.deepEqual(says("Look.", "", "Dig.", "Water.", "Rake."), ["1 of 5 lines changed", 3]);
});
