// Regenerates the snapcompact font data from the X.org misc-fixed 8x13 BDF
// font (public domain), GNU Unifont (SIL OFL 1.1), and the snapcompact
// normalization rules:
//
//   src/core/snapcompact/glyph_table.zig 8x13 glyphs, per-code-point folds, and
//                                        the Unifont fallback runs and widths
//   src/core/snapcompact/unifont.bin     Unifont fallback bitmaps, raw deflate
//
// Usage (node >= 24, whose Unicode 17 tables produced the checked-in data):
//   node scripts/snapcompact/gen_fonts.mjs [8x13.bdf] [unifont.hex.gz]
//   zig fmt src/core/snapcompact/
//
// The BDF defaults to the oh-my-pi checkout used for the port
// (/tmp/omp/crates/pi-natives/src/fonts/8x13.bdf); the Unifont hex defaults
// to /tmp/unifont.hex.gz, downloaded from
// https://unifoundry.com/pub/unifont/unifont-18.0.01/font-builds/unifont-18.0.01.hex.gz
// The output is checked in; rerun only when a font or the fold rules
// change. Unicode property data (NFKD, Extended_Pictographic, general
// categories) comes from the JS runtime, which is why this is a script
// rather than comptime Zig.

import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const bdfPath = process.argv[2] ?? "/tmp/omp/crates/pi-natives/src/fonts/8x13.bdf";
const unifontPath = process.argv[3] ?? "/tmp/unifont.hex.gz";
const outDir = path.resolve(here, "../../src/core/snapcompact");
const outPath = path.join(outDir, "glyph_table.zig");
const unifontOutPath = path.join(outDir, "unifont.bin");

// ---------------------------------------------------------------------------
// Font
// ---------------------------------------------------------------------------

const bdf = fs.readFileSync(bdfPath, "utf8");
const font = new Map();
for (const block of bdf.split("STARTCHAR").slice(1)) {
	const enc = Number(/^ENCODING (-?\d+)$/m.exec(block)?.[1] ?? -1);
	const bbx = /^BBX (.+)$/m.exec(block)?.[1];
	if (enc < 0) continue;
	if (bbx !== "8 13 0 -2") throw new Error(`unexpected BBX ${bbx} for U+${enc.toString(16)}`);
	const bitmap = /^BITMAP\n([\s\S]*?)ENDCHAR/m.exec(block)[1].trim().split("\n");
	if (bitmap.length !== 13) throw new Error(`glyph U+${enc.toString(16)} has ${bitmap.length} rows`);
	font.set(enc, bitmap.map((row) => Number.parseInt(row, 16)));
}

// GNU Unifont hex: `XXXX:<32 or 64 hex digits>`, 16 rows of 8 or 16 pixels.
const unifont = new Map();
for (const line of zlib.gunzipSync(fs.readFileSync(unifontPath)).toString("utf8").split("\n")) {
	if (line.length === 0) continue;
	const [code, hex] = line.split(":");
	if (hex.length !== 32 && hex.length !== 64) throw new Error(`unexpected Unifont row ${line}`);
	unifont.set(Number.parseInt(code, 16), Buffer.from(hex, "hex"));
}

// ---------------------------------------------------------------------------
// Normalization rules (mirrors packages/snapcompact/src/snapcompact.ts)
// ---------------------------------------------------------------------------

const CHAR_FOLD = {
	"\u2018": "'", "\u2019": "'", "\u201a": "'", "\u201b": "'",
	"\u201c": '"', "\u201d": '"', "\u201e": '"',
	"\u2032": "'", "\u2033": '"', "\u2035": "'", "\u2036": '"',
	"\u2039": "<", "\u203a": ">",
	"\u2010": "-", "\u2011": "-", "\u2012": "-", "\u2013": "-", "\u2014": "-", "\u2015": "-",
	"\u2212": "-", "\u2044": "/",
	"\u2024": ".", "\u2025": "..", "\u2026": "...", "\u22ef": "...",
	"\u2022": "*", "\u2023": "*", "\u2043": "-", "\u2219": "*", "\u25cf": "*", "\u25a0": "*", "\u25aa": "*",
	"\u2190": "<-", "\u2191": "^", "\u2192": "->", "\u2193": "v", "\u2194": "<->",
	"\u21d0": "<=", "\u21d2": "=>", "\u21d4": "<=>",
	"\u2713": "v", "\u2714": "v", "\u2717": "x", "\u2718": "x",
};

const EMOJI_FOLD = {
	"✅": "[OK]", "☑": "[OK]", "✔": "[OK]",
	"❌": "[FAIL]", "❎": "[FAIL]", "✖": "[FAIL]",
	"⚠": "[WARN]", "🚨": "[ALERT]", "ℹ": "[INFO]", "🐛": "[BUG]", "💥": "[CRASH]", "🔥": "[HOT]",
	"🔒": "[LOCK]", "🔓": "[UNLOCK]", "📁": "[DIR]", "📂": "[DIR]", "📄": "[FILE]", "📝": "[NOTE]",
	"🧪": "[TEST]", "⏳": "[WAIT]", "⌛": "[WAIT]", "🚀": "[RUN]",
};

const NEWLINE_GLYPH = 0x2588;
const LINE_BREAK = /[\n\r\u2028\u2029]/;
const WHITESPACE = /\s/;
const FORMAT = /\p{Cf}/u;
const UNRENDERABLE = /[\p{Cc}\p{Mn}\p{Me}\p{Cs}]/u;
const COMBINING_MARKS = /\p{M}+/gu;
const EMOJI_PICTOGRAPH = /\p{Extended_Pictographic}/u;

const isAsciiOrLatin1 = (cp) => (cp >= 0x20 && cp < 0x7f) || (cp >= 0xa0 && cp <= 0xff);

function foldToAscii(ch) {
	const decomposed = ch.normalize("NFKD").replace(COMBINING_MARKS, "");
	if (decomposed === ch) return undefined;
	let out = "";
	for (const part of decomposed) {
		if (isAsciiOrLatin1(part.codePointAt(0))) {
			out += part;
			continue;
		}
		const fold = CHAR_FOLD[part];
		if (fold === undefined) return undefined;
		out += fold;
	}
	return out;
}

// Glyphs the renderer carries beyond ASCII/Latin-1: every 8x13 glyph
// normalize keeps (the reference "supported" step: not whitespace, format,
// control, combining mark, emoji, or foldable to ASCII), plus the newline
// FULL BLOCK. Box drawing always folds to ASCII before the font is
// consulted, so its glyphs would be dead weight.
function wantsGlyph(cp) {
	if (!font.has(cp)) return false;
	if (isAsciiOrLatin1(cp)) return true;
	if (cp === NEWLINE_GLYPH) return true;
	// Box drawing folds to ASCII; Specials (U+FFFD marks invalid UTF-8)
	// print as `?`.
	if ((cp >= 0x2500 && cp <= 0x257f) || cp >= 0xfff0) return false;
	const ch = String.fromCodePoint(cp);
	return !(
		LINE_BREAK.test(ch) ||
		WHITESPACE.test(ch) ||
		FORMAT.test(ch) ||
		UNRENDERABLE.test(ch) ||
		EMOJI_FOLD[ch] !== undefined ||
		CHAR_FOLD[ch] !== undefined ||
		EMOJI_PICTOGRAPH.test(ch) ||
		foldToAscii(ch) !== undefined
	);
}

// Glyph order: ASCII 0x20..0x7E (index 0..94), Latin-1 0xA0..0xFF (95..190),
// then the extra code points ascending. Latin-1 gaps would break the direct
// index, so require them all.
const glyphCps = [];
for (let cp = 0x20; cp <= 0x7e; cp++) glyphCps.push(cp);
for (let cp = 0xa0; cp <= 0xff; cp++) glyphCps.push(cp);
for (const cp of glyphCps) if (!font.has(cp)) throw new Error(`font lacks U+${cp.toString(16)}`);
for (const cp of [...font.keys()].sort((a, b) => a - b)) {
	if (cp > 0xff && wantsGlyph(cp)) glyphCps.push(cp);
}
const glyphIndex = new Map(glyphCps.map((cp, i) => [cp, i]));

// Unifont fallback: a code point normalize would otherwise print as `?`
// (no 8x13 glyph, no fold, not dropped) keeps its Unifont glyph when the
// font has one. Private use, surrogates, noncharacters, controls, format
// characters, and the Specials block (U+FFF0..FFFF, whose U+FFFD marks
// invalid UTF-8 and must stay `?`) never reach this step or are excluded
// here. Narrow (8x16) and wide (16x16) glyphs are numbered separately; wide
// ones print across two cells.
const PRIVATE_USE = /\p{Co}/u;
const NONCHARACTER = (cp) => (cp >= 0xfdd0 && cp <= 0xfdef) || cp >= 0xfff0;
const unifontCps = { narrow: [], wide: [] };
const unifontIndex = new Map();
function unifontGlyph(cp) {
	const bits = unifont.get(cp);
	if (bits === undefined || NONCHARACTER(cp)) return undefined;
	const ch = String.fromCodePoint(cp);
	if (PRIVATE_USE.test(ch) || UNRENDERABLE.test(ch) || FORMAT.test(ch)) return undefined;
	let glyph = unifontIndex.get(cp);
	if (glyph === undefined) {
		const wide = bits.length === 32;
		const list = wide ? unifontCps.wide : unifontCps.narrow;
		glyph = UNIFONT_FLAG | (wide ? UNIFONT_WIDE_FLAG : 0) | list.length;
		list.push(cp);
		unifontIndex.set(cp, glyph);
	}
	return glyph;
}

// `keep` payload flags (must match `glyph` in normalize.zig): set for a
// Unifont glyph, and additionally for a 16px-wide one; the low bits index
// the narrow or wide Unifont bitmaps, or `glyph_bits` without the flag.
const UNIFONT_FLAG = 1 << 22;
const UNIFONT_WIDE_FLAG = 1 << 21;

// Classification kinds (must match `Kind` in normalize.zig).
const K = { fallback: 0, keep: 1, map: 2, str: 3, drop: 4, space: 5, brk: 6, fmt: 7 };

function classify(cp) {
	const ch = String.fromCodePoint(cp);
	if (LINE_BREAK.test(ch)) return { kind: K.brk };
	if (FORMAT.test(ch)) return { kind: K.fmt };
	if (WHITESPACE.test(ch)) return { kind: K.space };
	if (isAsciiOrLatin1(cp) || cp === NEWLINE_GLYPH) return { kind: K.keep, glyph: glyphIndex.get(cp) };
	const emoji = EMOJI_FOLD[ch];
	if (emoji !== undefined) return fold(emoji);
	const charFold = CHAR_FOLD[ch];
	if (charFold !== undefined) return fold(charFold);
	if (cp >= 0x2500 && cp <= 0x257f) {
		return fold(cp === 0x2502 || cp === 0x2503 ? "|" : cp === 0x2500 || cp === 0x2501 ? "-" : "+");
	}
	if (!EMOJI_PICTOGRAPH.test(ch) && glyphIndex.has(cp)) return { kind: K.keep, glyph: glyphIndex.get(cp) };
	const folded = foldToAscii(ch);
	if (folded !== undefined) return fold(folded);
	if (EMOJI_PICTOGRAPH.test(ch) || UNRENDERABLE.test(ch)) return { kind: K.drop };
	const fallback = unifontGlyph(cp);
	if (fallback !== undefined) return { kind: K.keep, glyph: fallback };
	return { kind: K.fallback };
}

function fold(text) {
	const chars = [...text];
	if (chars.length === 0) return { kind: K.drop };
	if (chars.length === 1) return { kind: K.map, target: chars[0].codePointAt(0) };
	return { kind: K.str, text };
}

// ---------------------------------------------------------------------------
// Range table
// ---------------------------------------------------------------------------

const pool = [];
const poolIndex = new Map();
function poolRef(text) {
	let ref = poolIndex.get(text);
	if (ref === undefined) {
		const bytes = Buffer.from(text, "utf8");
		const offset = pool.length;
		pool.push(...bytes);
		ref = { offset, len: bytes.length };
		poolIndex.set(text, ref);
	}
	return ref;
}

const entries = [];
let cur;
function flush() {
	if (cur && cur.kind !== K.fallback) entries.push(cur);
	cur = undefined;
}
for (let cp = 0; cp <= 0x10ffff; cp++) {
	if (cp >= 0xd800 && cp <= 0xdfff) {
		flush();
		continue;
	}
	const c = classify(cp);
	if (cur && cp === cur.start + cur.len && cur.kind === c.kind && cur.len < 1 << 17) {
		const extend =
			c.kind === K.keep
				? c.glyph === cur.glyph + cur.len
				: c.kind === K.map
					? c.target === cur.target + cur.len
					: c.kind === K.str
						? c.text === cur.text
						: true;
		if (extend) {
			cur.len++;
			continue;
		}
	}
	flush();
	cur = { start: cp, len: 1, ...c };
}
flush();

function packEntry(e) {
	let payload = 0;
	if (e.kind === K.keep) payload = e.glyph;
	else if (e.kind === K.map) payload = e.target;
	else if (e.kind === K.str) {
		const ref = poolRef(e.text);
		if (ref.offset >= 1 << 16 || ref.len >= 1 << 7) throw new Error("string pool overflow");
		payload = ref.offset | (ref.len << 16);
	}
	if (payload >= 1 << 23) throw new Error("payload overflow");
	return (
		BigInt(e.start) |
		(BigInt(e.len - 1) << 21n) |
		(BigInt(e.kind) << 38n) |
		(BigInt(payload) << 41n)
	);
}
const packed = entries.map(packEntry);

// ---------------------------------------------------------------------------
// Emit
// ---------------------------------------------------------------------------

const hex2 = (n) => `0x${n.toString(16).padStart(2, "0")}`;
const lines = [];
lines.push("//! GENERATED by scripts/snapcompact/gen_fonts.mjs; do not edit.");
lines.push("//!");
lines.push("//! Glyphs: X.org misc-fixed 8x13 (-Misc-Fixed-Medium-R-Normal--13-120-75-75-C-80-ISO10646-1),");
lines.push('//! COPYRIGHT "Public domain font.  Share and enjoy." (Markus Kuhn ucs-fonts).');
lines.push("//! Fallback glyphs: GNU Unifont 18.0.01 (SIL Open Font License 1.1), in unifont.bin.");
lines.push("//! Fold rules ported from oh-my-pi packages/snapcompact (MIT).");
lines.push("");
lines.push(`/// Glyph count; each glyph is 13 rows of one byte, MSB leftmost.`);
lines.push(`pub const glyph_count = ${glyphCps.length};`);
lines.push("pub const glyph_rows = 13;");
lines.push("");
lines.push("/// Unifont fallback glyphs in `unifont.bin` (raw deflate): first the");
lines.push("/// narrow ones, 16 rows of one byte, then the wide ones, 16 rows of two");
lines.push("/// big-endian bytes; MSB leftmost. Each list is in code point order.");
lines.push(`pub const unifont_narrow_count = ${unifontCps.narrow.length};`);
lines.push(`pub const unifont_wide_count = ${unifontCps.wide.length};`);
lines.push("pub const unifont_rows = 16;");
lines.push("");
lines.push("/// `keep` payload flags: a Unifont glyph, and a 16px-wide one.");
lines.push(`pub const unifont_flag = 0x${UNIFONT_FLAG.toString(16)};`);
lines.push(`pub const unifont_wide_flag = 0x${UNIFONT_WIDE_FLAG.toString(16)};`);
lines.push("");
lines.push("pub const glyph_bits = [glyph_count * glyph_rows]u8{");
for (const cp of glyphCps) {
	lines.push(`    ${font.get(cp).map(hex2).join(", ")}, // U+${cp.toString(16).toUpperCase().padStart(4, "0")}`);
}
lines.push("};");
lines.push("");
lines.push("/// Sorted code point ranges, packed as u64:");
lines.push("/// bits 0..20 start, 21..37 len-1, 38..40 kind, 41..63 payload.");
lines.push("/// Code points outside every range are unrenderable (`?` fallback).");
lines.push(`pub const ranges = [${packed.length}]u64{`);
for (let i = 0; i < packed.length; i += 4) {
	lines.push(`    ${packed.slice(i, i + 4).map((v) => `0x${v.toString(16)}`).join(", ")},`);
}
lines.push("};");
lines.push("");
lines.push("/// UTF-8 fold strings referenced by `str` ranges (offset | len << 16).");
let poolLit = "";
for (const b of pool) poolLit += b >= 0x20 && b < 0x7f && b !== 0x22 && b !== 0x5c ? String.fromCharCode(b) : `\\x${b.toString(16).padStart(2, "0")}`;
lines.push("pub const pool =");
for (let i = 0; i < poolLit.length; i += 96) {
	let end = Math.min(i + 96, poolLit.length);
	// never split an escape sequence
	const esc = poolLit.lastIndexOf("\\", end - 1);
	if (esc >= i && esc > end - 4 && end < poolLit.length) end = esc;
	lines.push(`    "${poolLit.slice(i, end)}"${end >= poolLit.length ? ";" : " ++"}`);
	i = end - 96;
}
lines.push("");

fs.writeFileSync(outPath, lines.join("\n"));
const unifontBits = Buffer.concat([
	...unifontCps.narrow.map((cp) => unifont.get(cp)),
	...unifontCps.wide.map((cp) => unifont.get(cp)),
]);
const unifontDeflated = zlib.deflateRawSync(unifontBits, { level: 9 });
fs.writeFileSync(unifontOutPath, unifontDeflated);
const bytes = glyphCps.length * 13 + packed.length * 8 + pool.length;
console.log(
	`glyphs=${glyphCps.length} ranges=${packed.length} pool=${pool.length}B approx_data=${bytes}B -> ${path.relative(process.cwd(), outPath)}`,
);
console.log(
	`unifont narrow=${unifontCps.narrow.length} wide=${unifontCps.wide.length} raw=${unifontBits.length}B deflated=${unifontDeflated.length}B -> ${path.relative(process.cwd(), unifontOutPath)}`,
);
