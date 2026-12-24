// What a person reads before they say yes must be all there is: nothing invisible in it, and no name that passes for our
// own words. A text that fails this isn't cut or cleaned but can't be approved on the phone.

/** Characters that show nothing by themselves, where they belong to what is seen: parts of an emoji, and the joiners of Arabic and Indic writing. */
const BELONGS =
  /\p{RGI_Emoji}|(?<=\p{Emoji})[\uFE0E\uFE0F]|(?<=[\p{scx=Arab}\p{scx=Syrc}\p{scx=Deva}\p{scx=Beng}\p{scx=Guru}\p{scx=Gujr}\p{scx=Orya}\p{scx=Taml}\p{scx=Telu}\p{scx=Knda}\p{scx=Mlym}\p{scx=Sinh}])[\u200C\u200D]/gv;
/** What shows nothing, moves what stands around it, or encloses it; last, two blanks that Unicode has no property for. */
const UNSEEN = /[[\p{C}\p{Zl}\p{Zp}\p{Default_Ignorable_Code_Point}\p{Me}\u2800\uFFFC]--[\n\t]]/v;
/** More marks on one letter than writing puts there: they cover the lines around it. */
const HEAPED = /[\p{Mn}&&\p{Script=Inherited}]{3}|\p{Mn}{5}/v;
/** Four empty lines, or a run of blanks as wide as the screen: what comes after is out of sight. */
const GAP = /\n(?:[^\S\n]*\n){4}|[^\S\n]{40}/;

/** Why a person wouldn't see all of `text`; undefined when they do. */
export function unseenIn(text: string): string | undefined {
  const plain = text.replace(BELONGS, "x").normalize("NFC");
  if (UNSEEN.test(plain) || HEAPED.test(plain)) return "It has characters that can't be seen, or that cover others.";
  return GAP.test(text) ? "It has a long gap, which hides what comes after it." : undefined;
}

/** The same of a name, which is one line. */
export const unseenInName = (name: string): string | undefined => (/[\n\t]/.test(name) ? "A name in it has a line break." : unseenIn(name));

/** What reads as a closing quote: a double one of any writing, or two single ones, commas or accents, or a double accent over a blank. */
const QUOTES = /["“”„‟«»″‶‴⁗ʺ˝ˮ״〃〝〞〟＂❝❞❠⹂🙶🙷🙸¨˵˶ᐦ゛ﾞ\u1CD3]|\s[\u030B\u030E\u030F\u3099]|['‘’‚‛‹›`´′‵ʹʻʼʽʾʿˈˊˋ՚՝׳＇❛❜❟,¸،，､΄ʹ᾽᾿`´῾Ꞌꞌߴߵ]{2,}/gu;
/** A name somebody else gave, whole, in quotes that nothing in it can close. One that can't be seen whole isn't shown. */
export const quoted = (name: string) => (unseenInName(name) === undefined ? `“${name.replace(QUOTES, "'")}”` : "(a name with hidden characters)");
