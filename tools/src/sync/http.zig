//! The HTTP/1.1 bridge — the same protocol, one request at a time.
//!
//! WHY A THIRD TRANSPORT
//! --------------------
//! A device that has been offline has two jobs and they want opposite things.
//!
//! RECONCILING is bounded, resumable work: offer what I wrote while I was
//! away, then page through what I missed. Every page is a question with an
//! answer, the answer fits in a response, and if the link dies halfway the
//! next attempt starts from the cursor the last answer carried. That is a
//! request/response shape, and forcing it through a long-lived socket makes it
//! worse: the socket has to survive the whole catch-up, and on a phone
//! changing cells during a week's backlog it will not.
//!
//! STAYING LIVE is unbounded, low-latency work: tell me the moment anything
//! changes, for as long as I am here. That is a socket, and a WebSocket is the
//! one shape that reaches a browser and crosses a proxy.
//!
//! So the engine serves both, on ONE port, and the client picks per phase —
//! HTTP to reconcile, WebSocket to stay live. See `client.Transport`.
//!
//! The second reason is duller and matters more in practice: an HTTP POST goes
//! through middleboxes that mangle anything else. Corporate proxies that strip
//! `Upgrade`, captive portals, SDKs that only expose a fetch API, a WAF that
//! will not pass a raw TCP line protocol. The HTTP bridge is the path that
//! works when the elegant one does not, which is why `--no-http` exists and is
//! not the default.
//!
//! THE SHAPE
//! ---------
//!     POST /sync        body: one or more protocol lines, newline-delimited
//!                       → the replies, newline-delimited, in order
//!     GET  /healthz     → {"ok":true,...}
//!     GET  /            → one line of text, for a human who guessed the port
//!
//! A request body carries its OWN `hello` as the first line, because an HTTP
//! request may arrive on a connection that has never been authenticated — that
//! is the point of it being stateless. On a keep-alive connection the
//! authentication from the first request still stands, so a client that keeps
//! its socket need not repeat itself, and one that cannot need not care.

const std = @import("std");

/// Longest request head this server will buffer before giving up. A head is
/// headers; 64 KiB is far past any legitimate one and bounds what an attacker
/// can make the server hold by sending a header and no blank line.
pub const max_head_bytes: usize = 64 * 1024;

/// Longest body. Matches the line protocol's own ceiling, because the body IS
/// protocol lines and a cap below theirs would refuse a push the socket
/// transport accepts.
pub const max_body_bytes: usize = 8 << 20;

pub const Error = error{
    Malformed,
    HeadTooLarge,
    BodyTooLarge,
    UnsupportedVersion,
};

pub const Request = struct {
    method: []const u8,
    target: []const u8,
    /// The whole head including the terminating blank line.
    head: []const u8,
    /// Bytes of head, i.e. where the body starts in the buffer.
    head_len: usize,
    content_length: usize,
    keep_alive: bool,
    /// `Origin`, when the caller sent one. A browser always does.
    origin: ?[]const u8,

    pub fn totalLen(self: Request) usize {
        return self.head_len + self.content_length;
    }

    /// Path without a query string.
    pub fn path(self: Request) []const u8 {
        if (std.mem.indexOfScalar(u8, self.target, '?')) |i| return self.target[0..i];
        return self.target;
    }

    pub fn is(self: Request, method: []const u8, p: []const u8) bool {
        return std.mem.eql(u8, self.method, method) and std.mem.eql(u8, self.path(), p);
    }
};

/// Case-insensitive substring search.
///
/// Written out because `std.ascii` does not offer one in this toolchain, and
/// the alternative — lowercasing the header into a buffer first — needs an
/// allocation on a path that runs per request per header.
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

/// Find a header's value in a request head, case-insensitively.
///
/// Its own implementation rather than `ws.header`'s, because that one is
/// tuned for the handshake and this one has to answer for `Content-Length`,
/// where getting "the first line that happens to contain the name" wrong means
/// reading the wrong number of body bytes — and then every following request
/// on the connection is misframed.
pub fn header(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next(); // the request line
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

/// Is this head a WebSocket upgrade?
///
/// Checked on the VALUE rather than on the header's presence: a proxy may add
/// `Connection: keep-alive, Upgrade` and a client may send `Upgrade: h2c`, and
/// treating either as a WebSocket handshake answers a plain HTTP request with
/// a `101` nobody asked for.
pub fn isWebSocketUpgrade(head: []const u8) bool {
    const upgrade = header(head, "Upgrade") orelse return false;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, upgrade, " \t"), "websocket")) return false;
    return header(head, "Sec-WebSocket-Key") != null;
}

/// Parse a head from `bytes`. Null means "not all of it has arrived yet".
pub fn parse(bytes: []const u8) Error!?Request {
    const end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse {
        if (bytes.len > max_head_bytes) return error.HeadTooLarge;
        return null;
    };
    const head_len = end + 4;
    const head = bytes[0..head_len];

    const first_line_end = std.mem.indexOf(u8, head, "\r\n") orelse return error.Malformed;
    const request_line = head[0..first_line_end];

    var parts = std.mem.tokenizeScalar(u8, request_line, ' ');
    const method = parts.next() orelse return error.Malformed;
    const target = parts.next() orelse return error.Malformed;
    const version = parts.next() orelse return error.Malformed;
    if (!std.mem.startsWith(u8, version, "HTTP/1.")) return error.UnsupportedVersion;

    var content_length: usize = 0;
    if (header(head, "Content-Length")) |v| {
        content_length = std.fmt.parseInt(usize, v, 10) catch return error.Malformed;
        if (content_length > max_body_bytes) return error.BodyTooLarge;
    }
    // Chunked bodies are refused rather than mis-read. Every client in this
    // repo sends a length, and a half-understood chunked decoder on the write
    // path of a permanent log is not a trade worth making.
    if (header(head, "Transfer-Encoding")) |te| {
        if (containsIgnoreCase(te, "chunked")) return error.Malformed;
    }

    // HTTP/1.1 keeps alive unless told otherwise; HTTP/1.0 is the reverse.
    const is_11 = std.mem.eql(u8, version, "HTTP/1.1");
    var keep_alive = is_11;
    if (header(head, "Connection")) |c| {
        if (containsIgnoreCase(c, "close")) {
            keep_alive = false;
        } else if (containsIgnoreCase(c, "keep-alive")) {
            keep_alive = true;
        }
    }

    return .{
        .method = method,
        .target = target,
        .head = head,
        .head_len = head_len,
        .content_length = content_length,
        .keep_alive = keep_alive,
        .origin = header(head, "Origin"),
    };
}

/// A parsed RESPONSE head, for the client half.
///
/// Its own function rather than a flag on `parse`: a response's first line is
/// `HTTP/1.1 200 OK` and a request's is `POST /sync HTTP/1.1`, so one parser
/// reading both would have to guess which it had, and the cost of guessing
/// wrong is reading the status code out of a method name.
pub const ResponseHead = struct {
    status: u16,
    head_len: usize,
    content_length: usize,
    keep_alive: bool,
    /// The status line, for an error message a person will read.
    status_line: []const u8,

    pub fn totalLen(self: ResponseHead) usize {
        return self.head_len + self.content_length;
    }
};

pub fn parseResponse(bytes: []const u8) Error!?ResponseHead {
    const end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse {
        if (bytes.len > max_head_bytes) return error.HeadTooLarge;
        return null;
    };
    const head_len = end + 4;
    const head = bytes[0..head_len];
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return error.Malformed;
    const status_line = head[0..line_end];

    var parts = std.mem.tokenizeScalar(u8, status_line, ' ');
    const version = parts.next() orelse return error.Malformed;
    if (!std.mem.startsWith(u8, version, "HTTP/1.")) return error.UnsupportedVersion;
    const code_text = parts.next() orelse return error.Malformed;
    const status = std.fmt.parseInt(u16, code_text, 10) catch return error.Malformed;

    var content_length: usize = 0;
    if (header(head, "Content-Length")) |v| {
        content_length = std.fmt.parseInt(usize, v, 10) catch return error.Malformed;
        if (content_length > max_body_bytes) return error.BodyTooLarge;
    }
    // A response with no length and no chunking ends at end-of-stream, which
    // a client holding the socket open for the next request cannot detect.
    // Refused rather than hung on.
    if (header(head, "Transfer-Encoding") != null) return error.Malformed;

    var keep_alive = std.mem.eql(u8, version, "HTTP/1.1");
    if (header(head, "Connection")) |c| {
        if (containsIgnoreCase(c, "close")) keep_alive = false;
    }

    return .{
        .status = status,
        .head_len = head_len,
        .content_length = content_length,
        .keep_alive = keep_alive,
        .status_line = status_line,
    };
}

pub const Response = struct {
    status: u16 = 200,
    reason: []const u8 = "OK",
    content_type: []const u8 = "application/x-ndjson",
    body: []const u8 = "",
    keep_alive: bool = true,
    /// Set for a browser caller that passed the origin allow-list. Omitted
    /// entirely otherwise: an absent CORS header refuses, and a wildcard one
    /// would hand every page on the internet a realm's contents.
    allow_origin: ?[]const u8 = null,
};

pub fn writeResponse(a: std.mem.Allocator, out: *std.ArrayList(u8), r: Response) !void {
    try out.print(a, "HTTP/1.1 {d} {s}\r\n", .{ r.status, r.reason });
    try out.print(a, "Content-Type: {s}\r\n", .{r.content_type});
    try out.print(a, "Content-Length: {d}\r\n", .{r.body.len});
    try out.print(a, "Connection: {s}\r\n", .{if (r.keep_alive) "keep-alive" else "close"});
    // A sync answer is the state of a realm at one instant. A proxy that
    // cached it would serve a device a document that had since changed, and
    // the device has no way to tell.
    try out.appendSlice(a, "Cache-Control: no-store\r\n");
    try out.appendSlice(a, "X-Content-Type-Options: nosniff\r\n");
    if (r.allow_origin) |o| {
        try out.print(a, "Access-Control-Allow-Origin: {s}\r\n", .{o});
        try out.appendSlice(a, "Access-Control-Allow-Headers: Content-Type\r\n");
        try out.appendSlice(a, "Access-Control-Allow-Methods: POST, GET, OPTIONS\r\n");
        try out.appendSlice(a, "Vary: Origin\r\n");
    }
    try out.appendSlice(a, "\r\n");
    try out.appendSlice(a, r.body);
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

test "a POST with a body parses, and reports where the body starts" {
    const raw = "POST /sync HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n\r\nhello world";
    const r = (try parse(raw)).?;
    try testing.expectEqualStrings("POST", r.method);
    try testing.expectEqualStrings("/sync", r.path());
    try testing.expectEqual(@as(usize, 11), r.content_length);
    try testing.expectEqualStrings("hello world", raw[r.head_len..][0..r.content_length]);
    try testing.expect(r.keep_alive);
    try testing.expect(r.is("POST", "/sync"));
}

test "a query string is not part of the path" {
    const r = (try parse("GET /healthz?deep=1 HTTP/1.1\r\n\r\n")).?;
    try testing.expectEqualStrings("/healthz", r.path());
    try testing.expect(r.is("GET", "/healthz"));
}

test "an incomplete head is not an error, it is not-yet" {
    try testing.expect((try parse("POST /sync HTTP/1.1\r\nHost: x\r\n")) == null);
}

test "headers are matched case-insensitively, by name not by substring" {
    const raw = "POST /sync HTTP/1.1\r\ncontent-length: 4\r\nX-Not-Content-Length: 99\r\n\r\nabcd";
    const r = (try parse(raw)).?;
    try testing.expectEqual(@as(usize, 4), r.content_length);
    try testing.expectEqualStrings("4", header(r.head, "Content-Length").?);
    try testing.expect(header(r.head, "Origin") == null);
}

test "only a real websocket handshake looks like one" {
    const ws_req = "GET /sync HTTP/1.1\r\nUpgrade: websocket\r\nSec-WebSocket-Key: abc\r\nConnection: Upgrade\r\n\r\n";
    try testing.expect(isWebSocketUpgrade((try parse(ws_req)).?.head));

    // `Upgrade` present but not a WebSocket, and a WebSocket name with no key.
    const h2c = "GET / HTTP/1.1\r\nUpgrade: h2c\r\nSec-WebSocket-Key: abc\r\n\r\n";
    try testing.expect(!isWebSocketUpgrade((try parse(h2c)).?.head));
    const keyless = "GET / HTTP/1.1\r\nUpgrade: websocket\r\n\r\n";
    try testing.expect(!isWebSocketUpgrade((try parse(keyless)).?.head));
    const plain = "POST /sync HTTP/1.1\r\nContent-Length: 0\r\n\r\n";
    try testing.expect(!isWebSocketUpgrade((try parse(plain)).?.head));
}

test "a chunked body is refused rather than mis-read" {
    try testing.expectError(error.Malformed, parse("POST /sync HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"));
}

test "a body past the ceiling is refused at the head" {
    const raw = "POST /sync HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n";
    try testing.expectError(error.BodyTooLarge, parse(raw));
}

test "HTTP/1.0 closes unless it asks not to" {
    try testing.expect(!(try parse("GET / HTTP/1.0\r\n\r\n")).?.keep_alive);
    try testing.expect((try parse("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n")).?.keep_alive);
    try testing.expect(!(try parse("GET / HTTP/1.1\r\nConnection: close\r\n\r\n")).?.keep_alive);
}

test "a response carries no CORS header unless an origin was allowed" {
    const a = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try writeResponse(a, &out, .{ .body = "{\"t\":\"pong\"}\n" });
    try testing.expect(std.mem.indexOf(u8, out.items, "Access-Control-Allow-Origin") == null);
    try testing.expect(std.mem.indexOf(u8, out.items, "Content-Length: 13\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "Cache-Control: no-store") != null);

    out.clearRetainingCapacity();
    try writeResponse(a, &out, .{ .body = "x", .allow_origin = "https://app.example.com" });
    try testing.expect(std.mem.indexOf(u8, out.items, "Access-Control-Allow-Origin: https://app.example.com") != null);
}

test "a response head parses its status, length and keep-alive" {
    const raw = "HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nContent-Length: 5\r\n\r\nabcde";
    const r = (try parseResponse(raw)).?;
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expectEqual(@as(usize, 5), r.content_length);
    try testing.expectEqualStrings("abcde", raw[r.head_len..r.totalLen()]);
    try testing.expect(r.keep_alive);
    try testing.expectEqualStrings("HTTP/1.1 200 OK", r.status_line);

    const refused = (try parseResponse("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")).?;
    try testing.expectEqual(@as(u16, 403), refused.status);
    try testing.expect(!refused.keep_alive);

    try testing.expect((try parseResponse("HTTP/1.1 200 OK\r\nContent-Len")) == null);
}

test "a response the client cannot frame is refused, not guessed at" {
    // No length and no way to know where the body ends.
    try testing.expectError(error.Malformed, parseResponse("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"));
    // A request fed to the response parser: refused on the version, which is
    // the first field that cannot be mistaken for the other shape.
    try testing.expectError(error.UnsupportedVersion, parseResponse("GET / HTTP/1.1\r\n\r\n"));
}
