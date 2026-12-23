//! Pure-Zig LaTeX-to-Unicode math renderer for Scene IR `math` nodes.
//! Converts common LaTeX formulas (Greek letters, operators, relations,
//! fractions, roots, superscripts, subscripts, and text wrappers) into clean
//! Unicode mathematical notation so TUI, TSP, SVG, and fallback surfaces render
//! readable formulas with zero external dependencies.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Renders a LaTeX math expression into clean Unicode text. Caller owns the
/// returned slice. Terminal escape bytes are stripped so output is safe on
/// every surface.
pub fn renderUnicode(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "$$") and std.mem.endsWith(u8, trimmed, "$$") and trimmed.len >= 4) {
        trimmed = std.mem.trim(u8, trimmed[2 .. trimmed.len - 2], " \t\r\n");
    } else if (std.mem.startsWith(u8, trimmed, "$") and std.mem.endsWith(u8, trimmed, "$") and trimmed.len >= 2) {
        trimmed = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
    } else if (std.mem.startsWith(u8, trimmed, "\\[") and std.mem.endsWith(u8, trimmed, "\\]") and trimmed.len >= 4) {
        trimmed = std.mem.trim(u8, trimmed[2 .. trimmed.len - 2], " \t\r\n");
    } else if (std.mem.startsWith(u8, trimmed, "\\(") and std.mem.endsWith(u8, trimmed, "\\)") and trimmed.len >= 4) {
        trimmed = std.mem.trim(u8, trimmed[2 .. trimmed.len - 2], " \t\r\n");
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try renderSlice(alloc, &out, trimmed, 0);
    return out.toOwnedSlice(alloc);
}

const max_depth = 24;

fn renderSlice(alloc: Allocator, out: *std.ArrayList(u8), input: []const u8, depth: usize) Allocator.Error!void {
    if (depth > max_depth) {
        try appendSanitized(alloc, out, input);
        return;
    }
    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (c == 0x1b or c == 0) {
            i += 1;
            continue;
        }
        if (c == '\\') {
            i = try renderCommand(alloc, out, input, i, depth);
            continue;
        }
        if (c == '^' or c == '_') {
            const is_sup = c == '^';
            i += 1;
            i = skipSpaces(input, i);
            const arg = extractGroupOrToken(input, i);
            i = arg.next_pos;
            var rendered: std.ArrayList(u8) = .empty;
            defer rendered.deinit(alloc);
            try renderSlice(alloc, &rendered, arg.content, depth + 1);
            try appendScript(alloc, out, rendered.items, is_sup);
            continue;
        }
        if (c == '{') {
            const group = extractGroupOrToken(input, i);
            i = group.next_pos;
            try renderSlice(alloc, out, group.content, depth + 1);
            continue;
        }
        if (c == '}') {
            i += 1;
            continue;
        }
        if (c == '~') {
            try out.append(alloc, ' ');
            i += 1;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                try out.append(alloc, ' ');
            }
            i = skipSpaces(input, i);
            continue;
        }
        try out.append(alloc, c);
        i += 1;
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
}

fn renderCommand(alloc: Allocator, out: *std.ArrayList(u8), input: []const u8, start: usize, depth: usize) Allocator.Error!usize {
    var i = start + 1;
    if (i >= input.len) return i;

    const first = input[i];
    // Single-character escapes and spacing commands.
    if (!std.ascii.isAlphabetic(first)) {
        i += 1;
        switch (first) {
            ',', ';', ':', ' ' => try out.append(alloc, ' '),
            '!' => {},
            '\\' => try out.appendSlice(alloc, " ; "),
            '{', '}', '%', '_', '&', '#', '$' => try out.append(alloc, first),
            '|' => try out.appendSlice(alloc, "‖"),
            else => try out.append(alloc, first),
        }
        return i;
    }

    const name_start = i;
    while (i < input.len and std.ascii.isAlphabetic(input[i])) : (i += 1) {}
    const name = input[name_start..i];

    // Structural commands taking arguments.
    if (std.mem.eql(u8, name, "frac") or std.mem.eql(u8, name, "dfrac") or std.mem.eql(u8, name, "tfrac")) {
        i = skipSpaces(input, i);
        const num_arg = extractGroupOrToken(input, i);
        i = skipSpaces(input, num_arg.next_pos);
        const den_arg = extractGroupOrToken(input, i);

        var num_buf: std.ArrayList(u8) = .empty;
        defer num_buf.deinit(alloc);
        var den_buf: std.ArrayList(u8) = .empty;
        defer den_buf.deinit(alloc);
        try renderSlice(alloc, &num_buf, num_arg.content, depth + 1);
        try renderSlice(alloc, &den_buf, den_arg.content, depth + 1);

        const num_simple = isSimpleTerm(num_buf.items);
        const den_simple = isSimpleDenominator(den_buf.items);
        if (!num_simple) try out.append(alloc, '(');
        try out.appendSlice(alloc, num_buf.items);
        if (!num_simple) try out.append(alloc, ')');
        try out.append(alloc, '/');
        if (!den_simple) try out.append(alloc, '(');
        try out.appendSlice(alloc, den_buf.items);
        if (!den_simple) try out.append(alloc, ')');
        return den_arg.next_pos;
    }

    if (std.mem.eql(u8, name, "sqrt")) {
        i = skipSpaces(input, i);
        if (i < input.len and input[i] == '[') {
            const close_bracket = std.mem.indexOfScalarPos(u8, input, i + 1, ']');
            if (close_bracket) |end| {
                var deg_buf: std.ArrayList(u8) = .empty;
                defer deg_buf.deinit(alloc);
                try renderSlice(alloc, &deg_buf, input[i + 1 .. end], depth + 1);
                try appendScript(alloc, out, deg_buf.items, true);
                i = skipSpaces(input, end + 1);
            }
        }
        const arg = extractGroupOrToken(input, i);
        var inner: std.ArrayList(u8) = .empty;
        defer inner.deinit(alloc);
        try renderSlice(alloc, &inner, arg.content, depth + 1);
        try out.appendSlice(alloc, "√");
        const simple = isSimpleTerm(inner.items);
        if (!simple) try out.append(alloc, '(');
        try out.appendSlice(alloc, inner.items);
        if (!simple) try out.append(alloc, ')');
        return arg.next_pos;
    }

    if (std.mem.eql(u8, name, "text") or
        std.mem.eql(u8, name, "mathrm") or
        std.mem.eql(u8, name, "mathbf") or
        std.mem.eql(u8, name, "mathit") or
        std.mem.eql(u8, name, "mathsf") or
        std.mem.eql(u8, name, "mathtt") or
        std.mem.eql(u8, name, "mathcal") or
        std.mem.eql(u8, name, "mathbb") or
        std.mem.eql(u8, name, "operatorname") or
        std.mem.eql(u8, name, "boldsymbol"))
    {
        i = skipSpaces(input, i);
        const arg = extractGroupOrToken(input, i);
        if (std.mem.eql(u8, name, "mathbb")) {
            if (blackboardSymbol(std.mem.trim(u8, arg.content, " \t"))) |sym| {
                try out.appendSlice(alloc, sym);
                return arg.next_pos;
            }
        }
        try renderSlice(alloc, out, arg.content, depth + 1);
        return arg.next_pos;
    }

    if (std.mem.eql(u8, name, "left") or std.mem.eql(u8, name, "right") or
        std.mem.eql(u8, name, "big") or std.mem.eql(u8, name, "Big") or
        std.mem.eql(u8, name, "bigg") or std.mem.eql(u8, name, "Bigg"))
    {
        i = skipSpaces(input, i);
        if (i < input.len and input[i] == '.') return i + 1;
        return i;
    }

    if (std.mem.eql(u8, name, "quad")) {
        if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
        try out.appendSlice(alloc, "  ");
        return skipSpaces(input, i);
    }
    if (std.mem.eql(u8, name, "qquad")) {
        if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
        try out.appendSlice(alloc, "    ");
        return skipSpaces(input, i);
    }

    if (lookupSymbol(name)) |sym| {
        try out.appendSlice(alloc, sym);
        return i;
    }

    if (isPlainFunctionName(name)) {
        try out.appendSlice(alloc, name);
        return i;
    }

    // Unknown command: preserve readable name without raw backslash noise.
    try out.appendSlice(alloc, name);
    return i;
}

const Extracted = struct {
    content: []const u8,
    next_pos: usize,
};

fn extractGroupOrToken(input: []const u8, pos: usize) Extracted {
    if (pos >= input.len) return .{ .content = "", .next_pos = pos };
    if (input[pos] == '{') {
        var depth: usize = 1;
        var i = pos + 1;
        while (i < input.len and depth > 0) : (i += 1) {
            if (input[i] == '\\' and i + 1 < input.len) {
                i += 1;
                continue;
            }
            if (input[i] == '{') depth += 1 else if (input[i] == '}') depth -= 1;
        }
        const content_end = if (depth == 0) i - 1 else i;
        return .{ .content = input[pos + 1 .. content_end], .next_pos = i };
    }
    if (input[pos] == '\\') {
        var i = pos + 1;
        if (i < input.len and std.ascii.isAlphabetic(input[i])) {
            while (i < input.len and std.ascii.isAlphabetic(input[i])) : (i += 1) {}
        } else if (i < input.len) {
            i += 1;
        }
        return .{ .content = input[pos..i], .next_pos = i };
    }
    const cp_len = std.unicode.utf8ByteSequenceLength(input[pos]) catch 1;
    const end = @min(pos + cp_len, input.len);
    return .{ .content = input[pos..end], .next_pos = end };
}

fn skipSpaces(input: []const u8, start: usize) usize {
    var i = start;
    while (i < input.len and (input[i] == ' ' or input[i] == '\t' or input[i] == '\r' or input[i] == '\n')) : (i += 1) {}
    return i;
}

fn isSimpleTerm(text: []const u8) bool {
    if (text.len == 0) return true;
    for (text) |c| {
        if (c == ' ' or c == '+' or c == '-' or c == '*' or c == '/' or c == '=' or c == ',') return false;
    }
    return true;
}

/// Denominators parenthesize implicit products like `2a` (`1/(2a)` vs `1/2a`),
/// keeping only single symbols or pure numbers bare (`1/2`, `x/y`).
fn isSimpleDenominator(text: []const u8) bool {
    if (!isSimpleTerm(text)) return false;
    if (text.len <= 1) return true;
    var all_digits = true;
    for (text) |c| {
        if (!std.ascii.isDigit(c) and c != '.') all_digits = false;
    }
    if (all_digits) return true;
    return (std.unicode.utf8CountCodepoints(text) catch 2) <= 1;
}

fn appendSanitized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| {
        if (c == 0x1b or c == 0) continue;
        try out.append(alloc, c);
    }
}

fn appendScript(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, is_sup: bool) Allocator.Error!void {
    if (text.len == 0) return;
    var all_mapped = true;
    var mapped: std.ArrayList(u8) = .empty;
    defer mapped.deinit(alloc);

    var it = (std.unicode.Utf8View.init(text) catch {
        try appendFallbackScript(alloc, out, text, is_sup);
        return;
    }).iterator();
    while (it.nextCodepoint()) |cp| {
        if (if (is_sup) superscriptFor(cp) else subscriptFor(cp)) |rep| {
            try mapped.appendSlice(alloc, rep);
        } else {
            all_mapped = false;
            break;
        }
    }
    if (all_mapped) {
        try out.appendSlice(alloc, mapped.items);
    } else {
        try appendFallbackScript(alloc, out, text, is_sup);
    }
}

fn appendFallbackScript(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, is_sup: bool) Allocator.Error!void {
    try out.append(alloc, if (is_sup) '^' else '_');
    const simple = isSimpleTerm(text) and text.len <= 1;
    if (!simple) try out.append(alloc, '(');
    try out.appendSlice(alloc, text);
    if (!simple) try out.append(alloc, ')');
}

fn superscriptFor(cp: u21) ?[]const u8 {
    return switch (cp) {
        '0' => "⁰",
        '1' => "¹",
        '2' => "²",
        '3' => "³",
        '4' => "⁴",
        '5' => "⁵",
        '6' => "⁶",
        '7' => "⁷",
        '8' => "⁸",
        '9' => "⁹",
        '+' => "⁺",
        '-' => "⁻",
        '=' => "⁼",
        '(' => "⁽",
        ')' => "⁾",
        'n' => "ⁿ",
        'i' => "ⁱ",
        'a' => "ᵃ",
        'b' => "ᵇ",
        'c' => "ᶜ",
        'd' => "ᵈ",
        'e' => "ᵉ",
        'f' => "ᶠ",
        'g' => "ᵍ",
        'h' => "ʰ",
        'j' => "ʲ",
        'k' => "ᵏ",
        'l' => "ˡ",
        'm' => "ᵐ",
        'o' => "ᵒ",
        'p' => "ᵖ",
        'r' => "ʳ",
        's' => "ˢ",
        't' => "ᵗ",
        'u' => "ᵘ",
        'v' => "ᵛ",
        'w' => "ʷ",
        'x' => "ˣ",
        'y' => "ʸ",
        'z' => "ᶻ",
        else => null,
    };
}

fn subscriptFor(cp: u21) ?[]const u8 {
    return switch (cp) {
        '0' => "₀",
        '1' => "₁",
        '2' => "₂",
        '3' => "₃",
        '4' => "₄",
        '5' => "₅",
        '6' => "₆",
        '7' => "₇",
        '8' => "₈",
        '9' => "₉",
        '+' => "₊",
        '-' => "₋",
        '=' => "₌",
        '(' => "₍",
        ')' => "₎",
        'a' => "ₐ",
        'e' => "ₑ",
        'h' => "ₕ",
        'i' => "ᵢ",
        'j' => "ⱼ",
        'k' => "ₖ",
        'l' => "ₗ",
        'm' => "ₘ",
        'n' => "ₙ",
        'o' => "ₒ",
        'p' => "ₚ",
        'r' => "ᵣ",
        's' => "ₛ",
        't' => "ₜ",
        'u' => "ᵤ",
        'v' => "ᵥ",
        'x' => "ₓ",
        else => null,
    };
}

fn blackboardSymbol(s: []const u8) ?[]const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "N", "ℕ" },
        .{ "Z", "ℤ" },
        .{ "Q", "ℚ" },
        .{ "R", "ℝ" },
        .{ "C", "ℂ" },
        .{ "P", "ℙ" },
        .{ "E", "𝔼" },
    });
    return map.get(s);
}

fn isPlainFunctionName(name: []const u8) bool {
    const set = std.StaticStringMap(void).initComptime(.{
        .{ "sin", {} },    .{ "cos", {} },  .{ "tan", {} },    .{ "cot", {} },
        .{ "sec", {} },    .{ "csc", {} },  .{ "arcsin", {} }, .{ "arccos", {} },
        .{ "arctan", {} }, .{ "sinh", {} }, .{ "cosh", {} },   .{ "tanh", {} },
        .{ "log", {} },    .{ "ln", {} },   .{ "exp", {} },    .{ "lim", {} },
        .{ "max", {} },    .{ "min", {} },  .{ "sup", {} },    .{ "inf", {} },
        .{ "det", {} },    .{ "dim", {} },  .{ "ker", {} },    .{ "deg", {} },
        .{ "arg", {} },    .{ "gcd", {} },  .{ "mod", {} },    .{ "Pr", {} },
    });
    return set.has(name);
}

fn lookupSymbol(name: []const u8) ?[]const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        // Greek lowercase
        .{ "alpha", "α" },
        .{ "beta", "β" },
        .{ "gamma", "γ" },
        .{ "delta", "δ" },
        .{ "epsilon", "ε" },
        .{ "varepsilon", "ε" },
        .{ "zeta", "ζ" },
        .{ "eta", "η" },
        .{ "theta", "θ" },
        .{ "vartheta", "ϑ" },
        .{ "iota", "ι" },
        .{ "kappa", "κ" },
        .{ "lambda", "λ" },
        .{ "mu", "μ" },
        .{ "nu", "ν" },
        .{ "xi", "ξ" },
        .{ "pi", "π" },
        .{ "varpi", "ϖ" },
        .{ "rho", "ρ" },
        .{ "varrho", "ϱ" },
        .{ "sigma", "σ" },
        .{ "varsigma", "ς" },
        .{ "tau", "τ" },
        .{ "upsilon", "υ" },
        .{ "phi", "φ" },
        .{ "varphi", "φ" },
        .{ "chi", "χ" },
        .{ "psi", "ψ" },
        .{ "omega", "ω" },
        // Greek uppercase
        .{ "Gamma", "Γ" },
        .{ "Delta", "Δ" },
        .{ "Theta", "Θ" },
        .{ "Lambda", "Λ" },
        .{ "Xi", "Ξ" },
        .{ "Pi", "Π" },
        .{ "Sigma", "Σ" },
        .{ "Upsilon", "Υ" },
        .{ "Phi", "Φ" },
        .{ "Psi", "Ψ" },
        .{ "Omega", "Ω" },
        // Operators & binary symbols
        .{ "pm", "±" },
        .{ "mp", "∓" },
        .{ "times", "×" },
        .{ "div", "÷" },
        .{ "cdot", "·" },
        .{ "ast", "∗" },
        .{ "star", "⋆" },
        .{ "circ", "∘" },
        .{ "bullet", "•" },
        .{ "oplus", "⊕" },
        .{ "otimes", "⊗" },
        .{ "odot", "⊙" },
        // Relations
        .{ "le", "≤" },
        .{ "leq", "≤" },
        .{ "ge", "≥" },
        .{ "geq", "≥" },
        .{ "ne", "≠" },
        .{ "neq", "≠" },
        .{ "approx", "≈" },
        .{ "equiv", "≡" },
        .{ "sim", "∼" },
        .{ "simeq", "≃" },
        .{ "cong", "≅" },
        .{ "propto", "∝" },
        .{ "ll", "≪" },
        .{ "gg", "≫" },
        // Logic & sets
        .{ "forall", "∀" },
        .{ "exists", "∃" },
        .{ "neg", "¬" },
        .{ "lnot", "¬" },
        .{ "land", "∧" },
        .{ "wedge", "∧" },
        .{ "lor", "∨" },
        .{ "vee", "∨" },
        .{ "in", "∈" },
        .{ "notin", "∉" },
        .{ "ni", "∋" },
        .{ "subset", "⊂" },
        .{ "subseteq", "⊆" },
        .{ "supset", "⊃" },
        .{ "supseteq", "⊇" },
        .{ "cup", "∪" },
        .{ "cap", "∩" },
        .{ "emptyset", "∅" },
        .{ "varnothing", "∅" },
        // Arrows
        .{ "to", "→" },
        .{ "rightarrow", "→" },
        .{ "leftarrow", "←" },
        .{ "leftrightarrow", "↔" },
        .{ "Rightarrow", "⇒" },
        .{ "Leftarrow", "⇐" },
        .{ "Leftrightarrow", "⇔" },
        .{ "implies", "⇒" },
        .{ "iff", "⇔" },
        .{ "mapsto", "↦" },
        .{ "uparrow", "↑" },
        .{ "downarrow", "↓" },
        // Calculus & big operators
        .{ "infty", "∞" },
        .{ "partial", "∂" },
        .{ "nabla", "∇" },
        .{ "sum", "∑" },
        .{ "prod", "∏" },
        .{ "int", "∫" },
        .{ "iint", "∬" },
        .{ "iiint", "∭" },
        .{ "oint", "∮" },
        // Geometry & misc
        .{ "angle", "∠" },
        .{ "perp", "⊥" },
        .{ "parallel", "∥" },
        .{ "triangle", "△" },
        .{ "degree", "°" },
        .{ "prime", "′" },
        .{ "dots", "…" },
        .{ "ldots", "…" },
        .{ "cdots", "⋯" },
        .{ "vdots", "⋮" },
        .{ "ddots", "⋱" },
        .{ "langle", "⟨" },
        .{ "rangle", "⟩" },
        .{ "lceil", "⌈" },
        .{ "rceil", "⌉" },
        .{ "lfloor", "⌊" },
        .{ "rfloor", "⌋" },
    });
    return map.get(name);
}

const testing = std.testing;

test "visual math renders quadratic, calculus, fractions, Greek, and roots to clean Unicode" {
    const cases = [_]struct { latex: []const u8, expected: []const u8 }{
        .{ .latex = "f(x) = a x^2 + b x + c", .expected = "f(x) = a x² + b x + c" },
        .{ .latex = "$$y = A \\sin(\\omega t + \\phi)$$", .expected = "y = A sin(ω t + φ)" },
        .{ .latex = "\\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}", .expected = "(-b ± √(b² - 4ac))/(2a)" },
        .{ .latex = "\\sum_{i=1}^{n} x_i \\leq \\infty", .expected = "∑ᵢ₌₁ⁿ xᵢ ≤ ∞" },
        .{ .latex = "\\int_0^{\\pi} \\cos(x)\\,dx = 0", .expected = "∫₀^(π) cos(x) dx = 0" },
        .{ .latex = "x \\in \\mathbb{R}, \\quad \\alpha \\to \\beta", .expected = "x ∈ ℝ,  α → β" },
        .{ .latex = "\\sqrt[3]{x + 1}", .expected = "³√(x + 1)" },
    };
    for (cases) |c| {
        const rendered = try renderUnicode(testing.allocator, c.latex);
        defer testing.allocator.free(rendered);
        try testing.expectEqualStrings(c.expected, rendered);
    }
}

test "visual math strips escape bytes and handles empty or unclosed braces safely" {
    const empty = try renderUnicode(testing.allocator, "   ");
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);

    const weird = try renderUnicode(testing.allocator, "\\frac{a+b}{c \x1b[31m");
    defer testing.allocator.free(weird);
    try testing.expect(std.mem.findScalar(u8, weird, 0x1b) == null);
    try testing.expect(std.mem.find(u8, weird, "(a+b)/") != null);
}
