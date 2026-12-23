const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const lexical_relevance = @import("../shared/lexical_relevance.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const default_limit: usize = 5;
pub const max_limit: usize = 20;
pub const max_cursor_bytes: usize = 160;

const primary_weight: f64 = 3.0;
const k1: f64 = 1.2;
const b: f64 = 0.75;
const min_secondary_evidence_token_bytes: usize = 2;
const short_secondary_token_bytes: usize = 4;

pub const Kind = enum {
    all,
    skill,
    mcp,

    pub fn includes(self: Kind, domain: Domain) bool {
        return self == .all or switch (domain) {
            .skill => self == .skill,
            .mcp => self == .mcp,
        };
    }
};

pub const Domain = enum {
    skill,
    mcp,
};

pub const RelevancePolicy = enum {
    compatible,
    intent,
};

pub const Request = struct {
    query: *const lexical_relevance.PreparedQuery,
    kind: Kind = .all,
    server: ?[]const u8 = null,
    limit: usize = default_limit,
    cursor: ?[]const u8 = null,
    relevance_policy: RelevancePolicy = .compatible,

    pub fn validate(self: Request) ValidationError!void {
        if (self.limit == 0 or self.limit > max_limit) return error.InvalidLimit;
        if (self.server) |server| {
            if (server.len == 0) return error.InvalidServer;
            if (self.kind == .skill) return error.ServerRequiresMcp;
        }
        if (self.query.raw.len == 0 and self.server == null) {
            return error.QueryOrServerRequired;
        }
        if (self.cursor) |cursor| {
            if (cursor.len == 0 or cursor.len > max_cursor_bytes) {
                return error.InvalidCursor;
            }
            if (self.kind == .all and self.server == null) {
                return error.CursorRequiresDomain;
            }
        }
    }

    pub fn includes(self: Request, domain: Domain) bool {
        if (self.server != null and domain == .skill) return false;
        return self.kind.includes(domain);
    }
};

pub const ValidationError = error{
    QueryOrServerRequired,
    InvalidLimit,
    InvalidServer,
    ServerRequiresMcp,
    CursorRequiresDomain,
    InvalidCursor,
};

pub const Document = struct {
    identities: [2][]const u8 = .{ "", "" },
    stable_key: []const u8,
    primary: [4][]const u8 = .{ "", "", "", "" },
    primary_extra: []const []const u8 = &.{},
    secondary: [3][]const u8 = .{ "", "", "" },
};

pub const Match = struct {
    document_index: usize,
};

pub const Page = struct {
    matches: []Match,
    total_matches: usize,
    start_offset: usize,
    fingerprint: u64,
    request_hash: u64,
    domain: Domain,

    pub fn deinit(self: *Page, alloc: Allocator) void {
        mem_utils.free(alloc, self.matches);
        self.* = undefined;
    }

    /// Returns an owned continuation cursor after the retained prefix. Null
    /// means the retained prefix reaches the final match.
    pub fn cursorAfter(
        self: Page,
        alloc: Allocator,
        retained_count: usize,
    ) (Allocator.Error || error{InvalidRetainedCount})!?[]u8 {
        if (retained_count > self.matches.len) return error.InvalidRetainedCount;
        const next_offset = self.start_offset + retained_count;
        if (next_offset >= self.total_matches) return null;
        return try renderCursor(
            alloc,
            self.domain,
            self.fingerprint,
            self.request_hash,
            next_offset,
        );
    }
};

pub const RetrieveError = Allocator.Error || error{
    InvalidCursor,
    StaleCursor,
};

const Ranked = struct {
    document_index: usize,
    exact_identity: bool,
    score: f64,
    primary_hits: u8,
};

const CorpusStats = struct {
    primary_average_length: f64,
    secondary_average_length: f64,
};

const Cursor = struct {
    domain: Domain,
    fingerprint: u64,
    request_hash: u64,
    offset: usize,
};

pub fn retrieve(
    alloc: Allocator,
    request: Request,
    domain: Domain,
    documents: []const Document,
) RetrieveError!Page {
    const fingerprint = catalogFingerprint(documents);
    const request_hash = requestHash(request, domain);
    const start_offset = if (request.cursor) |raw_cursor| cursor: {
        const parsed = parseCursor(raw_cursor) catch return error.InvalidCursor;
        if (parsed.domain != domain or parsed.request_hash != request_hash) {
            return error.InvalidCursor;
        }
        if (parsed.fingerprint != fingerprint) return error.StaleCursor;
        break :cursor parsed.offset;
    } else 0;

    const ranked = try alloc.alloc(Ranked, documents.len);
    defer mem_utils.free(alloc, ranked);
    var ranked_count: usize = 0;
    const stats = corpusStats(documents);
    var query_tokens_buf: [lexical_relevance.max_query_tokens][]const u8 = undefined;
    const query_tokens = extractQueryTokens(request.query.raw, &query_tokens_buf);
    var effective_query_tokens: usize = 0;
    var document_frequencies: [lexical_relevance.max_query_tokens]usize = undefined;
    for (query_tokens, 0..) |token, index| {
        if (token.len >= min_secondary_evidence_token_bytes and !isShortStopword(token)) {
            effective_query_tokens += 1;
        }
        document_frequencies[index] = corpusDocumentFrequency(documents, token);
    }

    for (documents, 0..) |document, document_index| {
        const exact_identity = lexical_relevance.containsCompleteIdentity(
            request.query.raw,
            &document.identities,
        ) or lexical_relevance.containsCompleteIdentity(
            request.query.raw,
            document.primary[0..1],
        );
        var primary_hits: u8 = 0;
        var secondary_hits: u8 = 0;
        var discriminative_secondary_hits: u8 = 0;
        var score: f64 = 0;
        const primary_length = primaryLength(document);
        const secondary_length = secondaryLength(document);
        for (query_tokens, 0..) |token, token_index| {
            const primary_tf = primaryTermFrequency(document, token);
            const secondary_tf = secondaryTermFrequency(document, token);
            if (primary_tf > 0) primary_hits +|= 1;
            if (secondary_tf > 0 and secondaryTokenProvidesEvidence(
                token,
                document_frequencies[token_index],
                documents.len,
                request.relevance_policy,
                request.server != null,
            )) {
                secondary_hits +|= 1;
                if (secondaryTokenIsDiscriminative(
                    document_frequencies[token_index],
                    documents.len,
                    request.relevance_policy,
                    request.server != null,
                )) {
                    discriminative_secondary_hits +|= 1;
                }
            }
            if (primary_tf == 0 and secondary_tf == 0) continue;

            const idf = inverseDocumentFrequency(
                documents.len,
                document_frequencies[token_index],
            );
            score += idf * (primary_weight * bm25Term(
                primary_tf,
                primary_length,
                stats.primary_average_length,
            ) +
                bm25Term(
                    secondary_tf,
                    secondary_length,
                    stats.secondary_average_length,
                ));
        }

        const inventory = request.query.raw.len == 0;
        const clear_match = clearMatch(
            query_tokens.len,
            effective_query_tokens,
            exact_identity,
            primary_hits,
            secondary_hits,
            discriminative_secondary_hits,
        );
        if (!inventory and !clear_match) continue;
        ranked[ranked_count] = .{
            .document_index = document_index,
            .exact_identity = exact_identity,
            .score = score,
            .primary_hits = primary_hits,
        };
        ranked_count += 1;
    }

    if (request.query.raw.len == 0) {
        sort_utils.sort(Ranked, ranked[0..ranked_count], documents, lessInventory);
    } else {
        sort_utils.sort(Ranked, ranked[0..ranked_count], documents, lessRelevance);
    }
    if (start_offset > ranked_count) return error.InvalidCursor;
    const end = @min(
        std.math.add(usize, start_offset, request.limit) catch ranked_count,
        ranked_count,
    );
    const page_matches = try alloc.alloc(Match, end - start_offset);
    errdefer mem_utils.free(alloc, page_matches);
    for (ranked[start_offset..end], 0..) |match, index| {
        page_matches[index] = .{
            .document_index = match.document_index,
        };
    }
    return .{
        .matches = page_matches,
        .total_matches = ranked_count,
        .start_offset = start_offset,
        .fingerprint = fingerprint,
        .request_hash = request_hash,
        .domain = domain,
    };
}

fn corpusStats(documents: []const Document) CorpusStats {
    if (documents.len == 0) {
        return .{
            .primary_average_length = 1,
            .secondary_average_length = 1,
        };
    }
    var primary_total: usize = 0;
    var secondary_total: usize = 0;
    for (documents) |document| {
        primary_total +|= primaryLength(document);
        secondary_total +|= secondaryLength(document);
    }
    const count: f64 = @floatFromInt(documents.len);
    return .{
        .primary_average_length = @max(1, @as(f64, @floatFromInt(primary_total)) / count),
        .secondary_average_length = @max(1, @as(f64, @floatFromInt(secondary_total)) / count),
    };
}

fn inverseDocumentFrequency(document_count: usize, document_frequency: usize) f64 {
    const count: f64 = @floatFromInt(document_count);
    const frequency: f64 = @floatFromInt(document_frequency);
    return @log(1.0 + (count - frequency + 0.5) / (frequency + 0.5));
}

fn bm25Term(term_frequency: usize, document_length: usize, average_length: f64) f64 {
    if (term_frequency == 0) return 0;
    const tf: f64 = @floatFromInt(term_frequency);
    const length: f64 = @floatFromInt(document_length);
    const normalization = 1.0 - b + b * length / average_length;
    return tf * (k1 + 1.0) / (tf + k1 * normalization);
}

fn corpusDocumentFrequency(documents: []const Document, token: []const u8) usize {
    var count: usize = 0;
    for (documents) |document| {
        if (primaryTermFrequency(document, token) > 0 or
            secondaryTermFrequency(document, token) > 0)
        {
            count += 1;
        }
    }
    return count;
}

fn primaryTermFrequency(document: Document, token: []const u8) usize {
    var count: usize = 0;
    for (document.primary) |field| count +|= termFrequency(field, token);
    for (document.primary_extra) |field| count +|= termFrequency(field, token);
    return count;
}

fn secondaryTermFrequency(document: Document, token: []const u8) usize {
    var count: usize = 0;
    for (document.secondary) |field| count +|= termFrequency(field, token);
    return count;
}

fn secondaryTokenProvidesEvidence(
    token: []const u8,
    document_frequency: usize,
    document_count: usize,
    relevance_policy: RelevancePolicy,
    server_scoped: bool,
) bool {
    if (document_count == 0 or token.len < min_secondary_evidence_token_bytes) return false;
    if (isShortStopword(token)) return false;
    if (token.len < short_secondary_token_bytes) {
        return document_frequency < document_count or
            document_count == 1 or
            (document_count <= 2 and (relevance_policy == .compatible or server_scoped));
    }
    return relevance_policy == .compatible or
        server_scoped or
        document_frequency < document_count or
        document_count == 1;
}

fn secondaryTokenIsDiscriminative(
    document_frequency: usize,
    document_count: usize,
    relevance_policy: RelevancePolicy,
    server_scoped: bool,
) bool {
    return document_frequency < document_count or
        document_count == 1 or
        server_scoped or
        (document_count <= 2 and relevance_policy == .compatible);
}

fn clearMatch(
    query_token_count: usize,
    effective_query_tokens: usize,
    exact_identity: bool,
    primary_hits: u8,
    secondary_hits: u8,
    discriminative_secondary_hits: u8,
) bool {
    return exact_identity or
        (query_token_count == 1 and primary_hits > 0) or
        (effective_query_tokens == 1 and (primary_hits > 0 or discriminative_secondary_hits > 0)) or
        @as(usize, primary_hits) + @as(usize, secondary_hits) >= 2;
}

fn isShortStopword(token: []const u8) bool {
    if (token.len < 2 or token.len > 3) return false;
    const stopwords = [_][]const u8{
        "am",  "an",  "as",  "at",  "be",  "by",  "do",  "if",  "in",  "is",
        "it",  "me",  "my",  "no",  "of",  "on",  "or",  "so",  "to",  "up",
        "us",  "we",  "all", "and", "any", "are", "but", "can", "did", "for",
        "had", "has", "her", "him", "his", "how", "its", "may", "not", "now",
        "off", "one", "our", "out", "own", "per", "she", "the", "too", "two",
        "via", "was", "who", "why", "you",
    };
    for (stopwords) |word| {
        if (word.len == token.len and std.ascii.eqlIgnoreCase(token, word)) return true;
    }
    return false;
}

const DecodedCodepoint = struct {
    cp: u21,
    len: usize,
};

fn decodeCodepoint(text: []const u8, index: usize) DecodedCodepoint {
    const first = text[index];
    if (first < 0x80) return .{ .cp = first, .len = 1 };
    const seq_len = std.unicode.utf8ByteSequenceLength(first) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (index + seq_len > text.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(text[index .. index + seq_len]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = seq_len };
}

fn isCjkCodepoint(cp: u21) bool {
    return (cp >= 0x3400 and cp <= 0x4DBF) or
        (cp >= 0x4E00 and cp <= 0x9FFF) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0x20000 and cp <= 0x2FA1F) or
        (cp >= 0x3040 and cp <= 0x309F) or
        (cp >= 0x30A0 and cp <= 0x30FF) or
        (cp >= 0xAC00 and cp <= 0xD7AF) or
        (cp >= 0x1100 and cp <= 0x11FF);
}

fn isNonAsciiSeparator(cp: u21) bool {
    return cp == 0x00A0 or
        cp == 0xFEFF or
        cp == 0xFFFD or
        (cp >= 0x2000 and cp <= 0x206F) or
        (cp >= 0x3000 and cp <= 0x303F) or
        (cp >= 0xFE30 and cp <= 0xFE4F) or
        (cp >= 0xFF00 and cp <= 0xFF0F) or
        (cp >= 0xFF1A and cp <= 0xFF20) or
        (cp >= 0xFF3B and cp <= 0xFF40) or
        (cp >= 0xFF5B and cp <= 0xFF65);
}

fn appendUniqueToken(out: [][]const u8, count: *usize, token: []const u8) void {
    if (token.len == 0 or count.* >= out.len) return;
    for (out[0..count.*]) |existing| {
        if (std.ascii.eqlIgnoreCase(existing, token)) return;
    }
    out[count.*] = token;
    count.* += 1;
}

fn extractQueryTokens(raw: []const u8, out: [][]const u8) [][]const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] < 0x80) {
            if (std.ascii.isAlphanumeric(raw[i])) {
                const start = i;
                while (i < raw.len and std.ascii.isAlphanumeric(raw[i])) : (i += 1) {}
                appendUniqueToken(out, &count, raw[start..i]);
            } else {
                i += 1;
            }
            continue;
        }
        const first = decodeCodepoint(raw, i);
        if (isCjkCodepoint(first.cp)) {
            const run_start = i;
            var prev_start = i;
            var chars: usize = 1;
            i += first.len;
            while (i < raw.len and raw[i] >= 0x80) {
                const next = decodeCodepoint(raw, i);
                if (!isCjkCodepoint(next.cp)) break;
                const cur_start = i;
                i += next.len;
                appendUniqueToken(out, &count, raw[prev_start..i]);
                prev_start = cur_start;
                chars += 1;
            }
            if (chars == 1) {
                appendUniqueToken(out, &count, raw[run_start..i]);
            }
            continue;
        }
        if (isNonAsciiSeparator(first.cp)) {
            i += first.len;
            continue;
        }
        const start = i;
        i += first.len;
        while (i < raw.len and raw[i] >= 0x80) {
            const next = decodeCodepoint(raw, i);
            if (isCjkCodepoint(next.cp) or isNonAsciiSeparator(next.cp)) break;
            i += next.len;
        }
        appendUniqueToken(out, &count, raw[start..i]);
    }
    return out[0..count];
}

fn isAsciiToken(token: []const u8) bool {
    for (token) |byte| {
        if (byte >= 0x80) return false;
    }
    return true;
}

fn primaryLength(document: Document) usize {
    var count: usize = 0;
    for (document.primary) |field| count +|= tokenCount(field);
    for (document.primary_extra) |field| count +|= tokenCount(field);
    return count;
}

fn secondaryLength(document: Document) usize {
    var count: usize = 0;
    for (document.secondary) |field| count +|= tokenCount(field);
    return count;
}

fn tokenCount(text: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] < 0x80) {
            if (std.ascii.isAlphanumeric(text[i])) {
                count += 1;
                while (i < text.len and std.ascii.isAlphanumeric(text[i])) : (i += 1) {}
            } else {
                i += 1;
            }
            continue;
        }
        const first = decodeCodepoint(text, i);
        if (isCjkCodepoint(first.cp)) {
            var chars: usize = 1;
            i += first.len;
            while (i < text.len and text[i] >= 0x80) {
                const next = decodeCodepoint(text, i);
                if (!isCjkCodepoint(next.cp)) break;
                i += next.len;
                chars += 1;
            }
            count += if (chars <= 1) chars else chars - 1;
            continue;
        }
        if (isNonAsciiSeparator(first.cp)) {
            i += first.len;
            continue;
        }
        count += 1;
        i += first.len;
        while (i < text.len and text[i] >= 0x80) {
            const next = decodeCodepoint(text, i);
            if (isCjkCodepoint(next.cp) or isNonAsciiSeparator(next.cp)) break;
            i += next.len;
        }
    }
    return count;
}

fn termFrequency(text: []const u8, token: []const u8) usize {
    if (token.len == 0 or token.len > text.len) return 0;
    const ascii_token = isAsciiToken(token);
    var count: usize = 0;
    var start: usize = 0;
    while (start <= text.len - token.len) : (start += 1) {
        const end = start + token.len;
        if (!std.ascii.eqlIgnoreCase(text[start..end], token)) continue;
        if (ascii_token) {
            if (start > 0 and std.ascii.isAlphanumeric(text[start - 1])) continue;
            if (end < text.len and std.ascii.isAlphanumeric(text[end])) continue;
        }
        count += 1;
        start = end - 1;
    }
    return count;
}

fn lessInventory(
    documents: []const Document,
    lhs: Ranked,
    rhs: Ranked,
) bool {
    return lessStableKey(documents, lhs.document_index, rhs.document_index);
}

fn lessRelevance(
    documents: []const Document,
    lhs: Ranked,
    rhs: Ranked,
) bool {
    if (lhs.exact_identity != rhs.exact_identity) return lhs.exact_identity;
    if (lhs.score != rhs.score) return lhs.score > rhs.score;
    if (lhs.primary_hits != rhs.primary_hits) return lhs.primary_hits > rhs.primary_hits;
    return lessStableKey(documents, lhs.document_index, rhs.document_index);
}

fn lessStableKey(
    documents: []const Document,
    lhs_index: usize,
    rhs_index: usize,
) bool {
    const lhs = documents[lhs_index].stable_key;
    const rhs = documents[rhs_index].stable_key;
    const shared = @min(lhs.len, rhs.len);
    for (lhs[0..shared], rhs[0..shared]) |lhs_byte, rhs_byte| {
        const lhs_lower = std.ascii.toLower(lhs_byte);
        const rhs_lower = std.ascii.toLower(rhs_byte);
        if (lhs_lower != rhs_lower) return lhs_lower < rhs_lower;
    }
    if (lhs.len != rhs.len) return lhs.len < rhs.len;
    return lhs_index < rhs_index;
}

fn catalogFingerprint(documents: []const Document) u64 {
    var xor_digest: u64 = 0;
    var sum_digest: u64 = 0;
    for (documents) |document| {
        var hash = std.hash.Wyhash.init(0x6361706162696c69);
        updateHashField(&hash, document.stable_key);
        for (document.identities) |field| updateHashField(&hash, field);
        for (document.primary) |field| updateHashField(&hash, field);
        for (document.primary_extra) |field| updateHashField(&hash, field);
        for (document.secondary) |field| updateHashField(&hash, field);
        const digest = hash.final();
        xor_digest ^= digest;
        sum_digest +%= digest *% 0x9e3779b97f4a7c15;
    }
    return xor_digest ^ std.math.rotl(u64, sum_digest, 17) ^ @as(u64, @intCast(documents.len));
}

fn requestHash(request: Request, domain: Domain) u64 {
    var hash = std.hash.Wyhash.init(0x7265717565737421);
    updateHashField(&hash, request.query.raw);
    hash.update(&.{@intFromEnum(domain)});
    hash.update(&.{@intFromEnum(request.relevance_policy)});
    if (request.server) |server| updateHashField(&hash, server);
    return hash.final();
}

fn updateHashField(hash: *std.hash.Wyhash, field: []const u8) void {
    const length: u64 = @intCast(field.len);
    hash.update(std.mem.asBytes(&length));
    hash.update(field);
}

fn renderCursor(
    alloc: Allocator,
    domain: Domain,
    fingerprint: u64,
    request_hash: u64,
    offset: usize,
) Allocator.Error![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "c1:{c}:{x}:{x}:{d}",
        .{
            if (domain == .skill) @as(u8, 's') else @as(u8, 'm'),
            fingerprint,
            request_hash,
            offset,
        },
    );
}

fn parseCursor(raw: []const u8) error{InvalidCursor}!Cursor {
    if (raw.len == 0 or raw.len > max_cursor_bytes) return error.InvalidCursor;
    var parts = std.mem.splitScalar(u8, raw, ':');
    const version = parts.next() orelse return error.InvalidCursor;
    const domain_raw = parts.next() orelse return error.InvalidCursor;
    const fingerprint_raw = parts.next() orelse return error.InvalidCursor;
    const request_hash_raw = parts.next() orelse return error.InvalidCursor;
    const offset_raw = parts.next() orelse return error.InvalidCursor;
    if (parts.next() != null or !std.mem.eql(u8, version, "c1") or domain_raw.len != 1) {
        return error.InvalidCursor;
    }
    const domain: Domain = switch (domain_raw[0]) {
        's' => .skill,
        'm' => .mcp,
        else => return error.InvalidCursor,
    };
    return .{
        .domain = domain,
        .fingerprint = std.fmt.parseInt(u64, fingerprint_raw, 16) catch
            return error.InvalidCursor,
        .request_hash = std.fmt.parseInt(u64, request_hash_raw, 16) catch
            return error.InvalidCursor,
        .offset = std.fmt.parseInt(usize, offset_raw, 10) catch
            return error.InvalidCursor,
    };
}

test "request validation rejects invalid source and cursor states" {
    const query = try lexical_relevance.prepare("monitor incidents");
    const empty = try lexical_relevance.prepare("");

    try (Request{ .query = &query }).validate();
    try (Request{ .query = &empty, .kind = .mcp, .server = "datadog" }).validate();
    try std.testing.expectError(
        error.QueryOrServerRequired,
        (Request{ .query = &empty }).validate(),
    );
    try std.testing.expectError(
        error.ServerRequiresMcp,
        (Request{ .query = &query, .kind = .skill, .server = "datadog" }).validate(),
    );
    try std.testing.expectError(
        error.InvalidLimit,
        (Request{ .query = &query, .limit = max_limit + 1 }).validate(),
    );
    try std.testing.expectError(
        error.InvalidCursor,
        (Request{ .query = &query, .cursor = "" }).validate(),
    );
    try std.testing.expectError(
        error.CursorRequiresDomain,
        (Request{ .query = &query, .cursor = "c1:s:1:1:1" }).validate(),
    );
}

test "corpus relevance prefers identities and rejects one weak generic hit" {
    const query = try lexical_relevance.prepare("datadog monitor incidents");
    const documents = [_]Document{
        .{
            .identities = .{ "prompt-master", "" },
            .stable_key = "skill:prompt-master",
            .primary = .{ "prompt-master", "", "", "" },
            .secondary = .{ "Write prompts for tools", "", "" },
        },
        .{
            .identities = .{ "mcp_datadog_list_monitors", "list_monitors" },
            .stable_key = "mcp:datadog:list_monitors",
            .primary = .{ "datadog", "list_monitors", "mcp_datadog_list_monitors", "" },
            .secondary = .{ "List Datadog monitors and incidents", "", "" },
        },
        .{
            .identities = .{ "mcp_other_list_tools", "list_tools" },
            .stable_key = "mcp:other:list_tools",
            .primary = .{ "other", "list_tools", "mcp_other_list_tools", "" },
            .secondary = .{ "Return tools from a server", "", "" },
        },
    };
    var page = try retrieve(
        std.testing.allocator,
        .{ .query = &query },
        .mcp,
        &documents,
    );
    defer page.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), page.total_matches);
    try std.testing.expectEqual(@as(usize, 1), page.matches.len);
    try std.testing.expectEqual(@as(usize, 1), page.matches[0].document_index);
}

test "relevance rejects isolated generic primary and short secondary evidence" {
    const documents = [_]Document{
        .{
            .identities = .{ "strategy-website", "" },
            .stable_key = "skill:strategy-website",
            .primary = .{ "strategy-website", "", "", "" },
            .secondary = .{
                "Website content, conversion optimization, and call-to-action guidance. Triggers on landing-page requests.",
                "",
                "",
            },
        },
        .{
            .identities = .{ "mcp_context7_query-docs", "" },
            .stable_key = "mcp:context7:query-docs",
            .primary = .{ "context7", "query-docs", "", "" },
            .secondary = .{ "Call this tool on every documentation request.", "", "" },
        },
    };
    const queries = [_][]const u8{
        "query production monitoring alerts and open incidents datadog pagerduty grafana sentry status page",
        "incident management on-call alerts",
    };
    for (queries) |raw_query| {
        const query = try lexical_relevance.prepare(raw_query);
        var page = try retrieve(
            std.testing.allocator,
            .{ .query = &query },
            .skill,
            &documents,
        );
        defer page.deinit(std.testing.allocator);

        try std.testing.expectEqual(@as(usize, 0), page.total_matches);
        try std.testing.expectEqual(@as(usize, 0), page.matches.len);
    }
}

test "exact server identity bypasses the two-hit relevance floor" {
    const query = try lexical_relevance.prepare("datadog");
    const documents = [_]Document{
        .{
            .identities = .{ "mcp_context7_query-docs", "" },
            .stable_key = "mcp:context7:query-docs",
            .primary = .{ "context7", "query-docs", "", "" },
        },
        .{
            .identities = .{ "mcp_datadog_list-monitors", "" },
            .stable_key = "mcp:datadog:list-monitors",
            .primary = .{ "datadog", "list-monitors", "", "" },
        },
    };
    var page = try retrieve(
        std.testing.allocator,
        .{ .query = &query, .kind = .mcp },
        .mcp,
        &documents,
    );
    defer page.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), page.total_matches);
    try std.testing.expectEqual(@as(usize, 1), page.matches.len);
    try std.testing.expectEqual(@as(usize, 1), page.matches[0].document_index);
}

test "rare short technical terms remain secondary evidence" {
    const query = try lexical_relevance.prepare("aws deployment");
    var documents: [32]Document = undefined;
    for (&documents, 0..) |*document, index| {
        document.* = .{
            .identities = .{ "generic-helper", "" },
            .stable_key = if (index == 0) "skill:cloud-helper" else "skill:generic-helper",
            .primary = .{ if (index == 0) "cloud-helper" else "generic-helper", "", "", "" },
            .secondary = .{
                if (index == 0) "AWS deployment guidance" else "General workflow guidance",
                "",
                "",
            },
        };
    }
    var page = try retrieve(
        std.testing.allocator,
        .{ .query = &query, .kind = .skill },
        .skill,
        &documents,
    );
    defer page.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), page.total_matches);
    try std.testing.expectEqual(@as(usize, 1), page.matches.len);
    try std.testing.expectEqual(@as(usize, 0), page.matches[0].document_index);
}

test "intent relevance rejects corpus-wide procedural description terms" {
    const query = try lexical_relevance.prepare("query list production monitors");
    const documents = [_]Document{
        .{
            .identities = .{ "mcp_context7_query-docs", "" },
            .stable_key = "mcp:context7:query-docs",
            .primary = .{ "context7", "query-docs", "", "" },
            .secondary = .{ "Query and list documentation", "", "" },
        },
        .{
            .identities = .{ "mcp_context7_resolve-library-id", "" },
            .stable_key = "mcp:context7:resolve-library-id",
            .primary = .{ "context7", "resolve-library-id", "", "" },
            .secondary = .{ "Query and list documentation", "", "" },
        },
    };
    var page = try retrieve(
        std.testing.allocator,
        .{ .query = &query, .kind = .mcp, .relevance_policy = .intent },
        .mcp,
        &documents,
    );
    defer page.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), page.total_matches);
    try std.testing.expectEqual(@as(usize, 0), page.matches.len);
}

test "inventory cursor partitions twenty eight tools without gaps" {
    const alloc = std.testing.allocator;
    const query = try lexical_relevance.prepare("");
    var name_storage: [28][24]u8 = undefined;
    var documents: [28]Document = undefined;
    for (&documents, 0..) |*document, index| {
        const name = try std.fmt.bufPrint(&name_storage[index], "mcp_datadog_tool_{d:0>2}", .{index});
        document.* = .{
            .identities = .{ name, "" },
            .stable_key = name,
            .primary = .{ "datadog", name, "", "" },
        };
    }

    var seen: [28]bool = @splat(false);
    var cursor: ?[]u8 = null;
    defer if (cursor) |value| alloc.free(value);
    var total_seen: usize = 0;
    while (true) {
        var page = try retrieve(
            alloc,
            .{
                .query = &query,
                .kind = .mcp,
                .server = "datadog",
                .limit = 5,
                .cursor = cursor,
            },
            .mcp,
            &documents,
        );
        defer page.deinit(alloc);
        for (page.matches) |match| {
            try std.testing.expect(!seen[match.document_index]);
            seen[match.document_index] = true;
            total_seen += 1;
        }
        const next = try page.cursorAfter(alloc, page.matches.len);
        if (cursor) |value| alloc.free(value);
        cursor = next;
        if (cursor == null) break;
    }
    try std.testing.expectEqual(@as(usize, 28), total_seen);
    for (seen) |value| try std.testing.expect(value);
}

test "cursor is bound to request and catalog fingerprint" {
    const alloc = std.testing.allocator;
    const query = try lexical_relevance.prepare("monitor incidents");
    const changed_query = try lexical_relevance.prepare("security signals");
    const documents = [_]Document{
        .{
            .identities = .{ "mcp_datadog_monitors", "" },
            .stable_key = "mcp:datadog:monitors",
            .primary = .{ "datadog", "monitors", "", "" },
            .secondary = .{ "Monitor incidents", "", "" },
        },
        .{
            .identities = .{ "mcp_datadog_incidents", "" },
            .stable_key = "mcp:datadog:incidents",
            .primary = .{ "datadog", "incidents", "", "" },
            .secondary = .{ "Monitor incidents", "", "" },
        },
    };
    var first = try retrieve(
        alloc,
        .{ .query = &query, .kind = .mcp, .server = "datadog", .limit = 1 },
        .mcp,
        &documents,
    );
    defer first.deinit(alloc);
    const cursor = (try first.cursorAfter(alloc, first.matches.len)).?;
    defer alloc.free(cursor);

    try std.testing.expectError(
        error.InvalidCursor,
        retrieve(
            alloc,
            .{
                .query = &changed_query,
                .kind = .mcp,
                .server = "datadog",
                .limit = 1,
                .cursor = cursor,
            },
            .mcp,
            &documents,
        ),
    );

    var changed_documents = documents;
    changed_documents[1].secondary[0] = "Changed catalog";
    try std.testing.expectError(
        error.StaleCursor,
        retrieve(
            alloc,
            .{
                .query = &query,
                .kind = .mcp,
                .server = "datadog",
                .limit = 1,
                .cursor = cursor,
            },
            .mcp,
            &changed_documents,
        ),
    );
}

test "large catalog retrieval remains bounded to the requested page" {
    const alloc = std.testing.allocator;
    const query = try lexical_relevance.prepare("monitor incidents");
    const documents = try alloc.alloc(Document, 10_000);
    defer alloc.free(documents);
    for (documents, 0..) |*document, index| {
        document.* = .{
            .identities = .{ "monitor", "" },
            .stable_key = if (index % 2 == 0) "monitor-even" else "monitor-odd",
            .primary = .{ "datadog", "monitor", "", "" },
            .secondary = .{ "Read monitor incidents", "", "" },
        };
    }
    var page = try retrieve(
        alloc,
        .{ .query = &query, .kind = .mcp, .server = "datadog", .limit = max_limit },
        .mcp,
        documents,
    );
    defer page.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 10_000), page.total_matches);
    try std.testing.expectEqual(max_limit, page.matches.len);
    const cursor = (try page.cursorAfter(alloc, page.matches.len)).?;
    defer alloc.free(cursor);
    try std.testing.expect(cursor.len <= max_cursor_bytes);
}

test "retrieval releases every allocation failure" {
    const Case = struct {
        fn run(alloc: Allocator) !void {
            const query = try lexical_relevance.prepare("monitor incidents");
            const documents = [_]Document{
                .{
                    .identities = .{ "monitor", "" },
                    .stable_key = "mcp:datadog:monitor",
                    .primary = .{ "datadog", "monitor", "", "" },
                    .secondary = .{ "Read monitor incidents", "", "" },
                },
                .{
                    .identities = .{ "incident", "" },
                    .stable_key = "mcp:datadog:incident",
                    .primary = .{ "datadog", "incident", "", "" },
                    .secondary = .{ "Read monitor incidents", "", "" },
                },
            };
            var page = try retrieve(
                alloc,
                .{ .query = &query, .kind = .mcp, .server = "datadog", .limit = 1 },
                .mcp,
                &documents,
            );
            defer page.deinit(alloc);
            const cursor = (try page.cursorAfter(alloc, page.matches.len)).?;
            alloc.free(cursor);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "short technical terms match in small catalogs while stopwords and ubiquitous noise stay rejected" {
    const documents = [_]Document{
        .{
            .identities = .{ "repo-helper", "" },
            .stable_key = "skill:repo-helper",
            .primary = .{ "repo-helper", "", "", "" },
            .secondary = .{ "Manage git branches, commits, and diffs with this tool", "", "" },
        },
        .{
            .identities = .{ "remote-runner", "" },
            .stable_key = "skill:remote-runner",
            .primary = .{ "remote-runner", "", "", "" },
            .secondary = .{ "Run commands over ssh tunnels on remote hosts with this tool", "", "" },
        },
        .{
            .identities = .{ "pg-client", "" },
            .stable_key = "skill:pg-client",
            .primary = .{ "pg-client", "", "", "" },
            .secondary = .{ "Execute read-only SQL queries against PostgreSQL with this tool", "", "" },
        },
        .{
            .identities = .{ "layout-audit", "" },
            .stable_key = "skill:layout-audit",
            .primary = .{ "layout-audit", "", "", "" },
            .secondary = .{ "Audit desktop ui contrast and spacing with this tool", "", "" },
        },
        .{
            .identities = .{ "mail-helper", "" },
            .stable_key = "skill:mail-helper",
            .primary = .{ "mail-helper", "", "", "" },
            .secondary = .{ "Send email messages to recipients with this tool", "", "" },
        },
    };

    const cases = [_]struct { query: []const u8, expected: usize }{
        .{ .query = "git", .expected = 0 },
        .{ .query = "git diffs", .expected = 0 },
        .{ .query = "ssh", .expected = 1 },
        .{ .query = "ssh tunnels", .expected = 1 },
        .{ .query = "sql", .expected = 2 },
        .{ .query = "ui", .expected = 3 },
    };
    for ([_]RelevancePolicy{ .compatible, .intent }) |policy| {
        for (cases) |case| {
            const query = try lexical_relevance.prepare(case.query);
            var page = try retrieve(
                std.testing.allocator,
                .{ .query = &query, .kind = .skill, .relevance_policy = policy },
                .skill,
                &documents,
            );
            defer page.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(usize, 1), page.total_matches);
            try std.testing.expectEqual(case.expected, page.matches[0].document_index);
        }
        for ([_][]const u8{ "and", "on", "the", "tool", "xyzzy" }) |noise| {
            const query = try lexical_relevance.prepare(noise);
            var page = try retrieve(
                std.testing.allocator,
                .{ .query = &query, .kind = .skill, .relevance_policy = policy },
                .skill,
                &documents,
            );
            defer page.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(usize, 0), page.total_matches);
        }
    }
}

test "chinese queries recall unspaced CJK descriptions and reject unrelated noise" {
    const documents = [_]Document{
        .{
            .identities = .{ "web-browse", "" },
            .stable_key = "skill:web-browse",
            .primary = .{ "web-browse", "", "", "" },
            .secondary = .{ "在互联网上搜索网页与新闻资料", "", "" },
        },
        .{
            .identities = .{ "screen-grab", "" },
            .stable_key = "skill:screen-grab",
            .primary = .{ "screen-grab", "", "", "" },
            .secondary = .{ "捕获当前窗口截图并保存为PNG", "", "" },
        },
        .{
            .identities = .{ "pg-client", "" },
            .stable_key = "skill:pg-client",
            .primary = .{ "pg-client", "", "", "" },
            .secondary = .{ "连接 PostgreSQL 数据库执行只读查询", "", "" },
        },
        .{
            .identities = .{ "mail-sender", "" },
            .stable_key = "skill:mail-sender",
            .primary = .{ "mail-sender", "", "", "" },
            .secondary = .{ "发送电子邮件和团队通知", "", "" },
        },
    };

    const cases = [_]struct { query: []const u8, expected: usize }{
        .{ .query = "搜索", .expected = 0 },
        .{ .query = "网页搜索", .expected = 0 },
        .{ .query = "截图", .expected = 1 },
        .{ .query = "数据库", .expected = 2 },
        .{ .query = "PostgreSQL 数据库", .expected = 2 },
    };
    for ([_]RelevancePolicy{ .compatible, .intent }) |policy| {
        for (cases) |case| {
            const query = try lexical_relevance.prepare(case.query);
            var page = try retrieve(
                std.testing.allocator,
                .{ .query = &query, .kind = .skill, .relevance_policy = policy },
                .skill,
                &documents,
            );
            defer page.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(usize, 1), page.total_matches);
            try std.testing.expectEqual(case.expected, page.matches[0].document_index);
        }
        for ([_][]const u8{ "天气预报", "音频剪辑" }) |unrelated| {
            const query = try lexical_relevance.prepare(unrelated);
            var page = try retrieve(
                std.testing.allocator,
                .{ .query = &query, .kind = .skill, .relevance_policy = policy },
                .skill,
                &documents,
            );
            defer page.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(usize, 0), page.total_matches);
        }
    }

    // Single-document catalog still matches a Chinese description query under .intent.
    const single_query = try lexical_relevance.prepare("搜索");
    var single_page = try retrieve(
        std.testing.allocator,
        .{ .query = &single_query, .kind = .skill, .relevance_policy = .intent },
        .skill,
        documents[0..1],
    );
    defer single_page.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), single_page.total_matches);
    try std.testing.expectEqual(@as(usize, 0), single_page.matches[0].document_index);
}
