//! Code highlighting for transcript markdown and diffs: a Zig (and ZON) scanner on top of
//! rune-kit's built-in scanners, which cover the other languages reirin sessions show.
//!
//! The scanner moves forward only and runs in linear time. It colours keywords, primitive
//! types, capitalised type names, builtins (`@import`), calls, string and character literals
//! (including `\\` multiline strings), numbers, comments, ZON and struct-init field names, and
//! punctuation.

use std::ops::Range;

use rune::Span;
use rune_kit::{
    Kit,
    markdown::{Block, parse_cached},
    syntax::{self, Highlight, Highlighter, Paint, Syntax, SyntaxTheme},
};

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

/// Colour-only spans for a standalone snippet, using the same scanner and palette as diffs.
pub fn spans(lang: Option<&str>, code: &str, k: &Kit) -> Vec<Span> {
    let highlighter = if lang.is_some_and(is_zig) {
        highlighter()
    } else {
        Highlighter::builtin()
    };
    SyntaxTheme::from_kit(k).spans(&highlighter.highlight(lang, code), 0)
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

/// Standalone fences that can be framed without changing Rune's Markdown semantics. Rune
/// does not expose code-block chrome, so keep it in charge of the surrounding Markdown and
/// leave nested fences, special diagrams/diffs, and cross-chunk reference links to its renderer.
pub fn standalone_fences(src: &str) -> Vec<Fence<'_>> {
    if !may_contain_fence(src) {
        return Vec::new();
    }
    let mut fences = Vec::new();
    let mut lines = src.split_inclusive('\n');
    let mut offset = 0;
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
            fences.push(Fence {
                source: start..offset,
                language,
                body: &src[body_start..body_end],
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
        if !parse_cached(&src[end..fence.source.start])
            .iter()
            .all(|block| blocks.next() == Some(block))
            || !matches!(blocks.next(), Some(Block::Code(code)) if same_code(code, fence.body))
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
}
