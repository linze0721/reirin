const std = @import("std");
const io_mod = @import("../shared/io.zig");
const i18n = @import("../i18n/i18n.zig");

pub const Options = struct {
    locale: i18n.Locale = .en,
};

pub const Response = enum {
    ok,
    failed,
};

fn callbackPage(comptime locale: i18n.Locale, comptime title: i18n.auth_browser.Msg, comptime detail: i18n.auth_browser.Msg) []const u8 {
    return "<!doctype html><html lang=\"" ++ @tagName(locale) ++ "\"><head><meta charset=\"utf-8\">" ++
        "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" ++
        "<title>reirin</title><style>" ++
        ":root{color-scheme:light dark}" ++
        "body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;" ++
        "background:#fff;color:#111;" ++
        "font:15px/1.6 ui-sans-serif,-apple-system,BlinkMacSystemFont,\"Segoe UI\",sans-serif}" ++
        "@media(prefers-color-scheme:dark){body{background:#0b0b0c;color:#f4f4f5}}" ++
        "main{text-align:center;padding:2rem;max-width:26rem}" ++
        "h1{margin:0 0 .5rem;font-size:1.125rem;font-weight:600;letter-spacing:-.01em}" ++
        "p{margin:0;font-size:.875rem;opacity:.62}" ++
        "</style></head><body><main><h1>" ++ i18n.auth_browser.text(locale, title) ++
        "</h1><p>" ++ i18n.auth_browser.text(locale, detail) ++ "</p></main></body></html>";
}

pub fn writeResponse(stream: std.Io.net.Stream, outcome: Response, options: Options) !void {
    const reply: struct { status: []const u8, body: []const u8 } = switch (options.locale) {
        inline else => |locale| switch (outcome) {
            .ok => .{
                .status = "200 OK",
                .body = comptime callbackPage(locale, .authorization_complete, .returning_to_reirin),
            },
            .failed => .{
                .status = "400 Bad Request",
                .body = comptime callbackPage(locale, .authorization_failed, .return_for_details),
            },
        },
    };
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io_mod.getIo(), &buffer);
    try writer.interface.print("HTTP/1.1 {s}\r\n", .{reply.status});
    try writer.interface.print(
        "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ reply.body.len, reply.body },
    );
    try writer.interface.flush();
}
