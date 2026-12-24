//! Code highlighting for transcript markdown and diffs: a Zig (and ZON) scanner on top of
//! rune-kit's built-in scanners, which cover the other languages reirin sessions show.
//!
//! The scanner moves forward only and runs in linear time. It colours keywords, primitive
//! types, capitalised type names, builtins (`@import`), calls, string and character literals
//! (including `\\` multiline strings), numbers, comments, ZON and struct-init field names, and
//! punctuation.

#[cfg(test)]
use std::cell::Cell;
use std::cell::RefCell;
use std::collections::HashMap;
use std::mem::size_of;
use std::ops::Range;

use rune::{Color, Span};
use rune_kit::{
    Kit,
    markdown::{Block, parse_cached},
    syntax::{self, Highlight, Highlighter, Paint, Syntax, SyntaxTheme},
};

const FENCE_CACHE_LIMIT: usize = 512;
const FENCE_CACHE_MAX_BYTES: usize = 8 * 1024 * 1024;
const SPANS_CACHE_LIMIT: usize = 1024;
const SPANS_CACHE_MAX_BYTES: usize = 8 * 1024 * 1024;
const MAX_CACHED_ENTRY_BYTES: usize = 256 * 1024;

/// Deterministic 64-bit FNV-1a hash for cache signatures.
fn fnv1a_hash(bytes: &[u8]) -> u64 {
    const OFFSET_BASIS: u64 = 0xcbf29ce484222325;
    const PRIME: u64 = 0x100000001b3;
    let mut hash = OFFSET_BASIS;
    for &byte in bytes {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(PRIME);
    }
    hash
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
struct KitThemeKey {
    dark: bool,
    text_base: [u32; 4],
    text_muted: [u32; 4],
    text_faint: [u32; 4],
    success_icon: [u32; 4],
    danger_icon: [u32; 4],
}

impl KitThemeKey {
    fn from_kit(k: &Kit) -> Self {
        let bits = |c: Color| {
            let norm = |f: f32| {
                if f == 0.0 {
                    0.0f32.to_bits()
                } else {
                    f.to_bits()
                }
            };
            [norm(c.r), norm(c.g), norm(c.b), norm(c.a)]
        };
        Self {
            dark: k.dark,
            text_base: bits(k.c.text_base),
            text_muted: bits(k.c.text_muted),
            text_faint: bits(k.c.text_faint),
            success_icon: bits(k.c.success.icon),
            danger_icon: bits(k.c.danger.icon),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
struct FenceKey {
    len: usize,
    hash: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct CachedFence {
    source: Range<usize>,
    language: Range<usize>,
    body: Range<usize>,
}

struct FenceEntry {
    source: Box<str>,
    fences: Vec<CachedFence>,
    last_used: u64,
}

impl FenceEntry {
    fn approx_bytes(&self) -> usize {
        self.source.len() + self.fences.len() * size_of::<CachedFence>()
    }
}

#[derive(Default)]
struct FenceCache {
    entries: HashMap<FenceKey, FenceEntry>,
    total_bytes: usize,
    tick: u64,
}

impl FenceCache {
    fn next_tick(&mut self) -> u64 {
        self.tick = self.tick.wrapping_add(1);
        self.tick
    }

    fn get(&mut self, key: FenceKey, src: &str) -> Option<&[CachedFence]> {
        let matched = self
            .entries
            .get(&key)
            .is_some_and(|entry| entry.source.as_ref() == src);
        if !matched {
            return None;
        }
        let tick = self.next_tick();
        let entry = self.entries.get_mut(&key)?;
        entry.last_used = tick;
        Some(entry.fences.as_slice())
    }

    fn insert(&mut self, key: FenceKey, src: &str, fences: Vec<CachedFence>) {
        if let Some(old) = self.entries.remove(&key) {
            self.total_bytes = self.total_bytes.saturating_sub(old.approx_bytes());
        }
        let tick = self.next_tick();
        let entry = FenceEntry {
            source: src.into(),
            fences,
            last_used: tick,
        };
        let entry_bytes = entry.approx_bytes();
        while self.entries.len() >= FENCE_CACHE_LIMIT
            || (self.total_bytes + entry_bytes > FENCE_CACHE_MAX_BYTES && !self.entries.is_empty())
        {
            let Some(&oldest_key) = self
                .entries
                .iter()
                .min_by_key(|(_, e)| e.last_used)
                .map(|(k, _)| k)
            else {
                break;
            };
            if let Some(removed) = self.entries.remove(&oldest_key) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.approx_bytes());
            }
        }
        self.total_bytes += entry_bytes;
        self.entries.insert(key, entry);
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
struct SpansKey {
    theme: KitThemeKey,
    lang_present: bool,
    lang_len: usize,
    lang_hash: u64,
    code_len: usize,
    code_hash: u64,
}

impl SpansKey {
    fn new(lang: Option<&str>, code: &str, k: &Kit) -> Self {
        let (lang_present, lang_len, lang_hash) = match lang {
            Some(l) => (true, l.len(), fnv1a_hash(l.as_bytes())),
            None => (false, 0, 0),
        };
        Self {
            theme: KitThemeKey::from_kit(k),
            lang_present,
            lang_len,
            lang_hash,
            code_len: code.len(),
            code_hash: fnv1a_hash(code.as_bytes()),
        }
    }
}

struct SpansEntry {
    lang: Option<Box<str>>,
    code: Box<str>,
    spans: Vec<Span>,
    last_used: u64,
}

impl SpansEntry {
    fn approx_bytes(&self) -> usize {
        self.code.len()
            + self.lang.as_ref().map_or(0, |l| l.len())
            + self.spans.len() * size_of::<Span>()
    }
}

#[derive(Default)]
struct SpansCache {
    entries: HashMap<SpansKey, SpansEntry>,
    total_bytes: usize,
    tick: u64,
}

impl SpansCache {
    fn next_tick(&mut self) -> u64 {
        self.tick = self.tick.wrapping_add(1);
        self.tick
    }

    fn get(&mut self, key: SpansKey, lang: Option<&str>, code: &str) -> Option<Vec<Span>> {
        let matched = self
            .entries
            .get(&key)
            .is_some_and(|entry| entry.lang.as_deref() == lang && entry.code.as_ref() == code);
        if !matched {
            return None;
        }
        let tick = self.next_tick();
        let entry = self.entries.get_mut(&key)?;
        entry.last_used = tick;
        Some(entry.spans.clone())
    }

    fn insert(&mut self, key: SpansKey, lang: Option<&str>, code: &str, spans: Vec<Span>) {
        if let Some(old) = self.entries.remove(&key) {
            self.total_bytes = self.total_bytes.saturating_sub(old.approx_bytes());
        }
        let tick = self.next_tick();
        let entry = SpansEntry {
            lang: lang.map(Box::from),
            code: code.into(),
            spans,
            last_used: tick,
        };
        let entry_bytes = entry.approx_bytes();
        while self.entries.len() >= SPANS_CACHE_LIMIT
            || (self.total_bytes + entry_bytes > SPANS_CACHE_MAX_BYTES && !self.entries.is_empty())
        {
            let Some(&oldest_key) = self
                .entries
                .iter()
                .min_by_key(|(_, e)| e.last_used)
                .map(|(k, _)| k)
            else {
                break;
            };
            if let Some(removed) = self.entries.remove(&oldest_key) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.approx_bytes());
            }
        }
        self.total_bytes += entry_bytes;
        self.entries.insert(key, entry);
    }
}

thread_local! {
    static FENCE_CACHE: RefCell<FenceCache> = RefCell::new(FenceCache::default());
    static SPANS_CACHE: RefCell<SpansCache> = RefCell::new(SpansCache::default());
}

#[cfg(test)]
thread_local! {
    static FENCE_COMPUTES: Cell<usize> = const { Cell::new(0) };
    static SPANS_COMPUTES: Cell<usize> = const { Cell::new(0) };
}

#[cfg(test)]
pub(crate) fn reset_caches_for_test() {
    FENCE_CACHE.with(|cache| *cache.borrow_mut() = FenceCache::default());
    SPANS_CACHE.with(|cache| *cache.borrow_mut() = SpansCache::default());
    FENCE_COMPUTES.with(|c| c.set(0));
    SPANS_COMPUTES.with(|c| c.set(0));
}

#[cfg(test)]
pub(crate) fn fence_compute_count() -> usize {
    FENCE_COMPUTES.with(Cell::get)
}

#[cfg(test)]
pub(crate) fn spans_compute_count() -> usize {
    SPANS_COMPUTES.with(Cell::get)
}

#[cfg(test)]
pub(crate) fn fence_cache_len() -> usize {
    FENCE_CACHE.with(|cache| cache.borrow().entries.len())
}

#[cfg(test)]
pub(crate) fn spans_cache_len() -> usize {
    SPANS_CACHE.with(|cache| cache.borrow().entries.len())
}

/// The highlighter for `DiffState::set_highlighter`: Zig and ZON by this module's scanner,
/// everything else by rune-kit's built-in scanners.
pub fn highlighter() -> Highlighter {
    Highlighter::new(highlight)
}

/// The highlighter for `Markdown::highlighter(highlight::for_markdown(&src))`: the built-in one
/// when `src` has no Zig or ZON fence, since rune-kit memoizes a document's elements only under
/// the built-in highlighter, and [`highlighter`] otherwise.
pub fn for_markdown(src: &str) -> Highlighter {
    if has_zig_fence(src) {
        highlighter()
    } else {
        Highlighter::builtin()
    }
}

fn compute_spans(lang: Option<&str>, code: &str, k: &Kit) -> Vec<Span> {
    #[cfg(test)]
    SPANS_COMPUTES.with(|c| c.set(c.get() + 1));
    let highlighter = if lang.is_some_and(is_zig) {
        highlighter()
    } else {
        Highlighter::builtin()
    };
    SyntaxTheme::from_kit(k).spans(&highlighter.highlight(lang, code), 0)
}

/// Colour-only spans for a standalone snippet, using the same scanner and palette as diffs.
/// Memoized in a bounded thread-local LRU cache keyed by language, content signature, and the
/// active `Kit` syntax palette.
pub fn spans(lang: Option<&str>, code: &str, k: &Kit) -> Vec<Span> {
    if code.is_empty() {
        return Vec::new();
    }
    let key = SpansKey::new(lang, code, k);
    if let Some(cached) = SPANS_CACHE.with(|cache| cache.borrow_mut().get(key, lang, code)) {
        return cached;
    }
    let computed = compute_spans(lang, code, k);
    if code.len() <= MAX_CACHED_ENTRY_BYTES {
        SPANS_CACHE.with(|cache| {
            cache.borrow_mut().insert(key, lang, code, computed.clone());
        });
    }
    computed
}

pub struct Fence<'a> {
    pub source: Range<usize>,
    pub language: &'a str,
    pub body: &'a str,
}

/// Fast check before scanning or splitting fenced code blocks.
pub fn may_contain_fence(src: &str) -> bool {
    src.contains("```") || src.contains("~~~")
}

fn materialize_fences<'a>(src: &'a str, cached: &[CachedFence]) -> Option<Vec<Fence<'a>>> {
    let mut out = Vec::with_capacity(cached.len());
    for fence in cached {
        src.get(fence.source.clone())?;
        let language = src.get(fence.language.clone())?;
        let body = src.get(fence.body.clone())?;
        out.push(Fence {
            source: fence.source.clone(),
            language,
            body,
        });
    }
    Some(out)
}

fn compute_standalone_fences(src: &str) -> Vec<CachedFence> {
    #[cfg(test)]
    FENCE_COMPUTES.with(|c| c.set(c.get() + 1));
    let mut fences = Vec::new();
    let mut lines = src.split_inclusive('\n');
    let mut offset = 0;
    let base_ptr = src.as_ptr() as usize;
    while let Some(line) = lines.next() {
        let start = offset;
        offset += line.len();
        let Some((mark, width, info)) = fence_line(line) else {
            continue;
        };
        if mark == '`' && info.contains('`') {
            continue;
        }
        let language = info
            .split(|c: char| c.is_whitespace() || c == '{' || c == ',')
            .next()
            .unwrap_or("");
        let lang_range = if language.is_empty() {
            0..0
        } else {
            let lang_start = language.as_ptr() as usize - base_ptr;
            lang_start..lang_start + language.len()
        };
        let body_start = offset;
        let mut body_end = offset;
        for line in lines.by_ref() {
            body_end = offset;
            offset += line.len();
            if fence_line(line)
                .is_some_and(|(ch, n, rest)| ch == mark && n >= width && rest.is_empty())
            {
                break;
            }
            body_end = offset;
        }
        if !["mermaid", "diff", "patch"]
            .iter()
            .any(|kind| language.eq_ignore_ascii_case(kind))
        {
            fences.push(CachedFence {
                source: start..offset,
                language: lang_range,
                body: body_start..body_end,
            });
        }
    }
    if fences.is_empty() {
        return fences;
    }

    // Cutting a fence out of a list or HTML block, or separating a reference definition
    // from its link, would change the document. Fall back to a single native Markdown view.
    let whole = parse_cached(src);
    let mut blocks = whole.iter();
    let mut end = 0;
    for fence in &fences {
        let body = &src[fence.body.clone()];
        if !parse_cached(&src[end..fence.source.start])
            .iter()
            .all(|block| blocks.next() == Some(block))
            || !matches!(blocks.next(), Some(Block::Code(code)) if same_code(code, body))
        {
            return Vec::new();
        }
        end = fence.source.end;
    }
    if blocks.eq(parse_cached(&src[end..]).iter()) {
        fences
    } else {
        Vec::new()
    }
}

/// Standalone fences that can be framed without changing Rune's Markdown semantics. Rune
/// does not expose code-block chrome, so keep it in charge of the surrounding Markdown and
/// leave nested fences, special diagrams/diffs, and cross-chunk reference links to its renderer.
/// Memoized in a bounded thread-local LRU cache keyed by source length and 64-bit content hash.
pub fn standalone_fences(src: &str) -> Vec<Fence<'_>> {
    if !may_contain_fence(src) {
        return Vec::new();
    }
    let key = FenceKey {
        len: src.len(),
        hash: fnv1a_hash(src.as_bytes()),
    };
    if let Some(fences) = FENCE_CACHE.with(|cache| {
        cache
            .borrow_mut()
            .get(key, src)
            .and_then(|cached| materialize_fences(src, cached))
    }) {
        return fences;
    }
    let computed = compute_standalone_fences(src);
    let materialized = materialize_fences(src, &computed).unwrap_or_default();
    if src.len() <= MAX_CACHED_ENTRY_BYTES {
        FENCE_CACHE.with(|cache| {
            cache.borrow_mut().insert(key, src, computed);
        });
    }
    materialized
}

fn same_code(parsed: &str, raw: &str) -> bool {
    parsed
        .trim_end_matches(['\n', '\r'])
        .lines()
        .eq(raw.trim_end_matches(['\n', '\r']).lines())
}

fn fence_line(line: &str) -> Option<(char, usize, &str)> {
    let mark = match *line.as_bytes().first()? {
        b'`' => '`',
        b'~' => '~',
        _ => return None,
    };
    let rest = line.trim_start_matches(mark);
    let width = line.len() - rest.len();
    (width >= 3).then_some((mark, width, rest.trim()))
}

/// Whether a code fence anywhere in `src` (in a list or quote too) names Zig or ZON as its
/// language.
fn has_zig_fence(src: &str) -> bool {
    ["```", "~~~"].iter().any(|fence| {
        let mark = fence.as_bytes()[0] as char;
        src.match_indices(fence).any(|(at, _)| {
            let info = src[at..]
                .trim_start_matches(mark)
                .trim_start_matches([' ', '\t']);
            let word = info
                .split(|c: char| c.is_whitespace() || c == '{' || c == ',')
                .next()
                .unwrap_or("");
            is_zig(word)
        })
    })
}

fn highlight(lang: Option<&str>, code: &str) -> Vec<Highlight> {
    match lang {
        Some(name) if is_zig(name) => zig(code),
        _ => syntax::builtin(lang, code),
    }
}

/// Whether a fence language or a path extension names Zig source or a ZON file.
fn is_zig(name: &str) -> bool {
    name.eq_ignore_ascii_case("zig") || name.eq_ignore_ascii_case("zon")
}

const KEYWORDS: &[&str] = &[
    "addrspace",
    "align",
    "allowzero",
    "and",
    "anyframe",
    "anytype",
    "asm",
    "async",
    "await",
    "break",
    "callconv",
    "catch",
    "comptime",
    "const",
    "continue",
    "defer",
    "else",
    "enum",
    "errdefer",
    "error",
    "export",
    "extern",
    "fn",
    "for",
    "if",
    "inline",
    "linksection",
    "noalias",
    "noinline",
    "nosuspend",
    "opaque",
    "or",
    "orelse",
    "packed",
    "pub",
    "resume",
    "return",
    "struct",
    "suspend",
    "switch",
    "test",
    "threadlocal",
    "try",
    "union",
    "unreachable",
    "usingnamespace",
    "var",
    "volatile",
    "while",
];

const PRIMITIVE_TYPES: &[&str] = &[
    "anyerror",
    "anyopaque",
    "bool",
    "c_char",
    "c_int",
    "c_long",
    "c_longdouble",
    "c_longlong",
    "c_short",
    "c_uint",
    "c_ulong",
    "c_ulonglong",
    "c_ushort",
    "comptime_float",
    "comptime_int",
    "f128",
    "f16",
    "f32",
    "f64",
    "f80",
    "isize",
    "noreturn",
    "type",
    "usize",
    "void",
];

const CONSTANTS: &[&str] = &["false", "null", "true", "undefined"];

fn kind(range: std::ops::Range<usize>, kind: Syntax) -> Highlight {
    (range, Paint::Kind(kind))
}

fn is_ident_start(b: u8) -> bool {
    b.is_ascii_alphabetic() || b == b'_'
}

fn is_ident_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

/// `u8`, `i32`, `u0`: arbitrary-width integer types.
fn is_int_type(word: &str) -> bool {
    let bytes = word.as_bytes();
    bytes.len() >= 2 && matches!(bytes[0], b'u' | b'i') && bytes[1..].iter().all(u8::is_ascii_digit)
}

/// The index of the first byte after the whitespace starting at `i`.
fn skip_space(bytes: &[u8], mut i: usize) -> usize {
    while i < bytes.len() && matches!(bytes[i], b' ' | b'\t' | b'\r' | b'\n') {
        i += 1;
    }
    i
}

/// The end of a quoted literal opened at `start` by `quote`: after the closing quote, or at the
/// line end when it is unterminated. Backslash escapes the next byte.
fn quoted_end(bytes: &[u8], start: usize, quote: u8) -> usize {
    let mut i = start + 1;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' if i + 1 < bytes.len() && bytes[i + 1] != b'\n' => i += 2,
            b'\n' => return i,
            b if b == quote => return i + 1,
            _ => i += 1,
        }
    }
    bytes.len()
}

fn line_end(bytes: &[u8], start: usize) -> usize {
    bytes[start..]
        .iter()
        .position(|&b| b == b'\n')
        .map_or(bytes.len(), |n| start + n)
}

/// The end of a number literal starting at `start`: decimal, `0x`, `0o` or `0b`, with `_`
/// separators, a fraction and an exponent (`e` for decimal, `p` for hex).
fn number_end(bytes: &[u8], start: usize) -> usize {
    let mut i = start;
    let hex = bytes[i] == b'0' && matches!(bytes.get(i + 1), Some(b'x' | b'X'));
    if bytes[i] == b'0'
        && matches!(
            bytes.get(i + 1),
            Some(b'x' | b'X' | b'o' | b'O' | b'b' | b'B')
        )
    {
        i += 2;
    }
    let digit = |b: u8| {
        if hex {
            b.is_ascii_hexdigit()
        } else {
            b.is_ascii_digit()
        }
    };
    let exponent = |b: u8| {
        if hex {
            matches!(b, b'p' | b'P')
        } else {
            matches!(b, b'e' | b'E')
        }
    };
    while i < bytes.len() {
        let b = bytes[i];
        let fraction = b == b'.' && bytes.get(i + 1).is_some_and(|&n| digit(n));
        if digit(b) || b == b'_' || fraction {
            i += 1;
        } else if exponent(b) {
            i += 1;
            if matches!(bytes.get(i), Some(b'+' | b'-')) {
                i += 1;
            }
        } else {
            break;
        }
    }
    i
}

/// Zig or ZON source as highlights, in order and not overlapping.
fn zig(code: &str) -> Vec<Highlight> {
    let bytes = code.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        match b {
            b'/' if bytes.get(i + 1) == Some(&b'/') => {
                let end = line_end(bytes, i);
                out.push(kind(i..end, Syntax::Comment));
                i = end;
            }
            b'\\' if bytes.get(i + 1) == Some(&b'\\') => {
                let end = line_end(bytes, i);
                out.push(kind(i..end, Syntax::String));
                i = end;
            }
            b'"' | b'\'' => {
                let end = quoted_end(bytes, i, b);
                out.push(kind(i..end, Syntax::String));
                i = end;
            }
            b'@' if bytes.get(i + 1) == Some(&b'"') => {
                // `@"identifier with spaces"`: an identifier, not a string.
                i = quoted_end(bytes, i + 1, b'"');
            }
            b'@' if bytes.get(i + 1).is_some_and(|&n| is_ident_start(n)) => {
                let mut end = i + 1;
                while end < bytes.len() && is_ident_char(bytes[end]) {
                    end += 1;
                }
                out.push(kind(i..end, Syntax::Function));
                i = end;
            }
            b'0'..=b'9' => {
                let end = number_end(bytes, i);
                out.push(kind(i..end, Syntax::Number));
                i = end;
            }
            b'.' if bytes.get(i + 1).is_some_and(|&n| is_ident_start(n)) => {
                out.push(kind(i..i + 1, Syntax::Punctuation));
                let start = i + 1;
                let mut end = start;
                while end < bytes.len() && is_ident_char(bytes[end]) {
                    end += 1;
                }
                // `.name = value` in a struct initialiser or ZON file names a field.
                let next = skip_space(bytes, end);
                let assigns = bytes.get(next) == Some(&b'=') && bytes.get(next + 1) != Some(&b'=');
                if assigns {
                    out.push(kind(start..end, Syntax::Property));
                } else if bytes.get(skip_space(bytes, end)) == Some(&b'(') {
                    out.push(kind(start..end, Syntax::Function));
                }
                i = end;
            }
            b if is_ident_start(b) => {
                let mut end = i + 1;
                while end < bytes.len() && is_ident_char(bytes[end]) {
                    end += 1;
                }
                let word = &code[i..end];
                let paint = if KEYWORDS.contains(&word) {
                    Some(Syntax::Keyword)
                } else if CONSTANTS.contains(&word) {
                    Some(Syntax::Number)
                } else if PRIMITIVE_TYPES.contains(&word) || is_int_type(word) {
                    Some(Syntax::Type)
                } else if bytes.get(skip_space(bytes, end)) == Some(&b'(') {
                    Some(Syntax::Function)
                } else if b.is_ascii_uppercase() {
                    Some(Syntax::Type)
                } else {
                    None
                };
                if let Some(p) = paint {
                    out.push(kind(i..end, p));
                }
                i = end;
            }
            b'{' | b'}' | b'[' | b']' | b'(' | b')' | b';' | b',' | b'.' | b':' | b'=' | b'+'
            | b'-' | b'*' | b'/' | b'%' | b'&' | b'|' | b'^' | b'!' | b'<' | b'>' | b'?' | b'~' => {
                let mut end = i + 1;
                while end < bytes.len()
                    && matches!(
                        bytes[end],
                        b'=' | b'+'
                            | b'-'
                            | b'*'
                            | b'%'
                            | b'&'
                            | b'|'
                            | b'^'
                            | b'!'
                            | b'<'
                            | b'>'
                            | b'.'
                    )
                    && !(bytes[end] == b'.'
                        && bytes.get(end + 1).is_some_and(|&n| is_ident_start(n)))
                {
                    end += 1;
                }
                out.push(kind(i..end, Syntax::Punctuation));
                i = end;
            }
            _ => {
                // Whitespace, and any byte of a non-ASCII character: plain. Advancing a whole
                // character keeps every later range on a character boundary.
                i += code[i..].chars().next().map_or(1, char::len_utf8);
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kinds(code: &str) -> Vec<(&str, Syntax)> {
        zig(code)
            .into_iter()
            .filter_map(|(r, p)| match p {
                Paint::Kind(k) if k != Syntax::Punctuation => Some((&code[r], k)),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn standalone_fences_keep_copy_source_byte_exact() {
        let src = "## Header\r\n\r\n````zig\r\n// ```\r\nconst π = 3;\r\n````\r\n\r\n~~~sh\necho ok\n~~~\n";
        let fences = standalone_fences(src);
        assert_eq!(fences.len(), 2);
        assert_eq!(fences[0].language, "zig");
        assert_eq!(fences[0].body, "// ```\r\nconst π = 3;\r\n");
        assert_eq!(&src[fences[1].source.clone()], "~~~sh\necho ok\n~~~\n");
    }

    #[test]
    fn fenced_snippets_do_not_break_links_or_special_blocks() {
        let cross_reference =
            "See [example].\n\n```zig\nconst v = 1;\n```\n\n[example]: https://example.com";
        assert!(standalone_fences(cross_reference).is_empty());
        assert!(standalone_fences("> ```zig\n> const v = 1;\n> ```").is_empty());
        assert!(
            standalone_fences("```diff\n-old\n+new\n```\n\n```mermaid\ngraph TD\n```").is_empty()
        );
    }

    #[test]
    fn colours_declarations_builtins_and_calls() {
        let code = "const std = @import(\"std\");\npub fn main() !void {\n    std.debug.print(\"{d}\\n\", .{42});\n}\n";
        assert_eq!(
            kinds(code),
            vec![
                ("const", Syntax::Keyword),
                ("@import", Syntax::Function),
                ("\"std\"", Syntax::String),
                ("pub", Syntax::Keyword),
                ("fn", Syntax::Keyword),
                ("main", Syntax::Function),
                ("void", Syntax::Type),
                ("print", Syntax::Function),
                ("\"{d}\\n\"", Syntax::String),
                ("42", Syntax::Number),
            ]
        );
    }

    #[test]
    fn colours_types_constants_comments_and_multiline_strings() {
        let code = "/// doc\nconst Point = struct { x: u32 = 0x1F, ok: bool = true };\nconst s =\n    \\\\line one\n;\n";
        assert_eq!(
            kinds(code),
            vec![
                ("/// doc", Syntax::Comment),
                ("const", Syntax::Keyword),
                ("Point", Syntax::Type),
                ("struct", Syntax::Keyword),
                ("u32", Syntax::Type),
                ("0x1F", Syntax::Number),
                ("bool", Syntax::Type),
                ("true", Syntax::Number),
                ("const", Syntax::Keyword),
                ("\\\\line one", Syntax::String),
            ]
        );
    }

    #[test]
    fn colours_zon_fields() {
        let code = ".{\n    .name = .reirin,\n    .version = \"0.0.1\",\n}\n";
        assert_eq!(
            kinds(code),
            vec![
                ("name", Syntax::Property),
                ("version", Syntax::Property),
                ("\"0.0.1\"", Syntax::String)
            ]
        );
    }

    #[test]
    fn keeps_ranges_on_character_boundaries() {
        let code = "const café = \"ü\"; // ✓\n";
        for (r, _) in zig(code) {
            assert!(code.is_char_boundary(r.start) && code.is_char_boundary(r.end));
        }
    }

    #[test]
    fn falls_back_to_the_builtin_scanners() {
        assert!(!highlight(Some("rust"), "fn main() {}").is_empty());
        assert!(!highlight(Some("ZIG"), "const x = 1;").is_empty());
        assert!(highlight(None, "const x = 1;").is_empty());
    }

    #[test]
    fn markdown_uses_the_builtin_highlighter_without_zig_fences() {
        assert!(for_markdown("```rust\nfn main() {}\n```\n").is_builtin());
        assert!(!for_markdown("text\n\n- item\n  ``` zig\n  const x = 1;\n  ```\n").is_builtin());
        assert!(!for_markdown("~~~zon\n.{}\n~~~\n").is_builtin());
    }

    #[test]
    fn standalone_fences_memoizes_hits_and_invalidates_on_content_change() {
        reset_caches_for_test();
        let src = "## Header\r\n\r\n````zig\r\n// ```\r\nconst π = 3;\r\n````\r\n\r\n~~~rust\nfn hi() {}\n~~~\n";
        let first = standalone_fences(src);
        assert_eq!(fence_compute_count(), 1);
        assert_eq!(first.len(), 2);
        assert_eq!(first[0].language, "zig");
        assert_eq!(first[0].body, "// ```\r\nconst π = 3;\r\n");
        assert_eq!(&src[first[1].source.clone()], "~~~rust\nfn hi() {}\n~~~\n");

        // Second call with identical text hits the cache and keeps byte-exact slices.
        let second = standalone_fences(src);
        assert_eq!(fence_compute_count(), 1);
        assert_eq!(second.len(), 2);
        assert_eq!(second[0].source, first[0].source);
        assert_eq!(second[0].language, first[0].language);
        assert_eq!(second[0].body, first[0].body);
        assert_eq!(second[1].source, first[1].source);
        assert_eq!(second[1].language, first[1].language);
        assert_eq!(second[1].body, first[1].body);

        // Non-standalone fences (e.g. diff/mermaid) are also memoized as empty results.
        let special = "```diff\n-old\n+new\n```\n";
        assert!(standalone_fences(special).is_empty());
        assert_eq!(fence_compute_count(), 2);
        assert!(standalone_fences(special).is_empty());
        assert_eq!(fence_compute_count(), 2);

        // Changing content invalidates the entry and recomputes exact offsets.
        let updated = "## Header\r\n\r\n````zig\r\n// ```\r\nconst π = 4;\r\n````\r\n";
        let third = standalone_fences(updated);
        assert_eq!(fence_compute_count(), 3);
        assert_eq!(third.len(), 1);
        assert_eq!(third[0].body, "// ```\r\nconst π = 4;\r\n");
    }

    #[test]
    fn spans_memoizes_hits_and_invalidates_on_content_language_and_theme_change() {
        reset_caches_for_test();
        let light = crate::theme::kit(false, crate::theme::Motion::Off);
        let dark = crate::theme::kit(true, crate::theme::Motion::Off);
        let code = "const std = @import(\"std\");\npub fn main() void {}\n";

        let expected_light =
            SyntaxTheme::from_kit(light).spans(&highlighter().highlight(Some("zig"), code), 0);
        let first = spans(Some("zig"), code, light);
        assert_eq!(spans_compute_count(), 1);
        assert_eq!(first, expected_light);

        // Repeated call with identical inputs hits cache.
        let second = spans(Some("zig"), code, light);
        assert_eq!(spans_compute_count(), 1);
        assert_eq!(second, expected_light);

        // Language change invalidates cache.
        let rust_spans = spans(Some("rust"), code, light);
        assert_eq!(spans_compute_count(), 2);
        assert_eq!(
            rust_spans,
            SyntaxTheme::from_kit(light)
                .spans(&Highlighter::builtin().highlight(Some("rust"), code), 0)
        );

        // Content change invalidates cache.
        let updated_code = "const std = @import(\"std\");\npub fn main() !void {}\n";
        let updated_spans = spans(Some("zig"), updated_code, light);
        assert_eq!(spans_compute_count(), 3);
        assert_eq!(
            updated_spans,
            SyntaxTheme::from_kit(light)
                .spans(&highlighter().highlight(Some("zig"), updated_code), 0)
        );

        // Theme switch invalidates cache and matches SyntaxTheme::from_kit(dark) exactly.
        let expected_dark =
            SyntaxTheme::from_kit(dark).spans(&highlighter().highlight(Some("zig"), code), 0);
        let dark_spans = spans(Some("zig"), code, dark);
        assert_eq!(spans_compute_count(), 4);
        assert_eq!(dark_spans, expected_dark);
        assert_ne!(dark_spans, expected_light);

        // Switching back to light reuses the previously cached light spans.
        let light_again = spans(Some("zig"), code, light);
        assert_eq!(spans_compute_count(), 4);
        assert_eq!(light_again, expected_light);
    }

    #[test]
    fn caches_enforce_bounded_lru_eviction_and_skip_oversized_entries() {
        reset_caches_for_test();
        let kit = crate::theme::kit(false, crate::theme::Motion::Off);

        // Fence cache: keep a hot entry alive while overflowing FENCE_CACHE_LIMIT.
        let hot_fence = "Hot block\n\n```zig\nconst hot = 1;\n```\n";
        assert_eq!(standalone_fences(hot_fence).len(), 1);
        for i in 0..(FENCE_CACHE_LIMIT + 32) {
            if i % 64 == 0 {
                let _ = standalone_fences(hot_fence);
            }
            let doc = format!("Turn {i}\n\n```zig\nconst v{i} = {i};\n```\n");
            assert_eq!(standalone_fences(&doc).len(), 1);
        }
        assert!(fence_cache_len() <= FENCE_CACHE_LIMIT);
        let before_hot = fence_compute_count();
        assert_eq!(standalone_fences(hot_fence).len(), 1);
        assert_eq!(fence_compute_count(), before_hot);

        // Oversized fence document bypasses cache insertion.
        let len_before_huge = fence_cache_len();
        let huge_doc = format!(
            "```zig\n{}\n```\n",
            "const x = 1;\n".repeat(MAX_CACHED_ENTRY_BYTES / 10 + 1)
        );
        assert_eq!(standalone_fences(&huge_doc).len(), 1);
        assert_eq!(fence_cache_len(), len_before_huge);

        // Spans cache: keep a hot entry alive while overflowing SPANS_CACHE_LIMIT.
        let hot_code = "const hot: u32 = 42;";
        assert!(!spans(Some("zig"), hot_code, kit).is_empty());
        for i in 0..(SPANS_CACHE_LIMIT + 32) {
            if i % 64 == 0 {
                let _ = spans(Some("zig"), hot_code, kit);
            }
            let snippet = format!("const item_{i}: u32 = {i};");
            assert!(!spans(Some("zig"), &snippet, kit).is_empty());
        }
        assert!(spans_cache_len() <= SPANS_CACHE_LIMIT);
        let before_hot_spans = spans_compute_count();
        assert!(!spans(Some("zig"), hot_code, kit).is_empty());
        assert_eq!(spans_compute_count(), before_hot_spans);

        // Oversized snippet bypasses spans cache insertion.
        let spans_len_before_huge = spans_cache_len();
        let huge_code = "const x = 1;\n".repeat(MAX_CACHED_ENTRY_BYTES / 10 + 1);
        assert!(!spans(Some("zig"), &huge_code, kit).is_empty());
        assert_eq!(spans_cache_len(), spans_len_before_huge);
    }
}
