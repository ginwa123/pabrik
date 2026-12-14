//! OIDC single sign-on helpers shared by the HTTP handlers and the App context.
//!
//! The flow is the standard authorization-code one with PKCE:
//!   1. `/api/auth/oidc/login` mints a state + verifier, signs them into a short
//!      lived cookie and redirects to the provider's authorization endpoint.
//!   2. `/api/auth/oidc/callback` verifies that cookie, exchanges the code at the
//!      token endpoint, reads the userinfo endpoint, then provisions/maps a local
//!      user and mints the ordinary `pabrik_session` cookie.
//!
//! Nothing here touches the network or the database: every function is pure so
//! the handlers stay thin and the tricky parts (PKCE, signed state) are testable.

const std = @import("std");

pub const default_scopes = "openid profile email";

/// The `--auth-oidc-*` flags, resolved into one value.
pub const OidcConfig = struct {
    issuer: []const u8,
    client_id: []const u8,
    client_secret: []const u8,
    /// Explicit callback URL; when null the handler derives it from the request.
    redirect_url: ?[]const u8 = null,
    scopes: []const u8 = default_scopes,
    /// Endpoint overrides. An ingress terminates TLS and the browser reaches
    /// the provider's public origin, while the pod often cannot: the
    /// authorization URL stays public, token/userinfo go to the in-cluster
    /// Service. Unset fields come from discovery.
    authorization_url: ?[]const u8 = null,
    token_url: ?[]const u8 = null,
    userinfo_url: ?[]const u8 = null,
};

/// The subset of `/.well-known/openid-configuration` this flow needs.
pub const Discovery = struct {
    issuer: []const u8,
    authorization_endpoint: []const u8,
    token_endpoint: []const u8,
    userinfo_endpoint: ?[]const u8 = null,
};

/// What the userinfo endpoint (or the id_token claims) told us.
pub const UserInfo = struct {
    subject: []const u8,
    email: []const u8,
    name: []const u8,
};

/// The decoded state cookie.
pub const State = struct {
    state: []const u8,
    verifier: []const u8,
    next: []const u8,
};

pub fn trimIssuer(issuer: []const u8) []const u8 {
    return std.mem.trimEnd(u8, issuer, "/");
}

pub fn discoveryUrl(allocator: std.mem.Allocator, issuer: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/.well-known/openid-configuration", .{trimIssuer(issuer)});
}

/// Parse a provider's discovery document into the subset the flow needs.
pub fn parseDiscovery(allocator: std.mem.Allocator, body: []const u8) !Discovery {
    const Doc = struct {
        issuer: []const u8,
        authorization_endpoint: []const u8,
        token_endpoint: []const u8,
        userinfo_endpoint: ?[]const u8 = null,
    };
    const doc = try std.json.parseFromSliceLeaky(Doc, allocator, body, .{ .ignore_unknown_fields = true });
    return .{
        .issuer = doc.issuer,
        .authorization_endpoint = doc.authorization_endpoint,
        .token_endpoint = doc.token_endpoint,
        .userinfo_endpoint = doc.userinfo_endpoint,
    };
}

/// RFC 3986 percent-encoding: unreserved characters pass through, everything
/// else becomes `%XX`. A space is `%20` (query strings here are not forms).
pub fn percentEncode(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.append(allocator, c);
        } else {
            try out.appendSlice(allocator, &.{ '%', hex[c >> 4], hex[c & 0x0f] });
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Build the provider authorization URL. Every value is encoded here, so the
/// caller passes raw text.
pub fn buildAuthorizeUrl(
    allocator: std.mem.Allocator,
    authorization_endpoint: []const u8,
    client_id: []const u8,
    redirect_uri: []const u8,
    scopes: []const u8,
    state: []const u8,
    code_challenge: []const u8,
) ![]u8 {
    const sep: []const u8 = if (std.mem.indexOfScalar(u8, authorization_endpoint, '?') == null) "?" else "&";
    const enc = struct {
        fn one(a: std.mem.Allocator, s: []const u8) ![]u8 {
            return percentEncode(a, s);
        }
    };
    const e_client = try enc.one(allocator, client_id);
    defer allocator.free(e_client);
    const e_redirect = try enc.one(allocator, redirect_uri);
    defer allocator.free(e_redirect);
    const e_scope = try enc.one(allocator, scopes);
    defer allocator.free(e_scope);
    const e_state = try enc.one(allocator, state);
    defer allocator.free(e_state);
    const e_challenge = try enc.one(allocator, code_challenge);
    defer allocator.free(e_challenge);
    return std.fmt.allocPrint(
        allocator,
        "{s}{s}response_type=code&client_id={s}&redirect_uri={s}&scope={s}&state={s}&code_challenge={s}&code_challenge_method=S256",
        .{ authorization_endpoint, sep, e_client, e_redirect, e_scope, e_state, e_challenge },
    );
}

fn base64Url(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const out = try allocator.alloc(u8, enc.calcSize(bytes.len));
    _ = enc.encode(out, bytes);
    return out;
}

/// A fresh PKCE verifier: 32 random bytes, base64url, 43 characters.
pub fn newVerifier(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var random: [32]u8 = undefined;
    io.random(&random);
    return base64Url(allocator, &random);
}

/// `BASE64URL(SHA256(verifier))`, the S256 code challenge.
pub fn challengeFor(allocator: std.mem.Allocator, verifier: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    return base64Url(allocator, &digest);
}

/// A fresh opaque state value (16 random bytes, hex).
pub fn newState(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var random: [16]u8 = undefined;
    io.random(&random);
    return std.fmt.allocPrint(allocator, "{x}", .{random});
}

fn hmac(secret: []const u8, message: []const u8) [32]u8 {
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, message, secret);
    return mac;
}

/// Sign `{state, verifier, next}` into one cookie value:
/// `base64url(payload) "." base64url(HMAC-SHA256(secret, payload))`.
pub fn signState(allocator: std.mem.Allocator, secret: []const u8, value: State) ![]u8 {
    const payload = try std.fmt.allocPrint(allocator, "{s}\n{s}\n{s}", .{ value.state, value.verifier, value.next });
    defer allocator.free(payload);
    const mac = hmac(secret, payload);
    const e_payload = try base64Url(allocator, payload);
    defer allocator.free(e_payload);
    const e_mac = try base64Url(allocator, &mac);
    defer allocator.free(e_mac);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ e_payload, e_mac });
}

/// Verify and decode a cookie produced by `signState`. Returns null for any
/// malformed or tampered value; never distinguishes which check failed.
pub fn verifyState(allocator: std.mem.Allocator, secret: []const u8, cookie: []const u8) !?State {
    const dot = std.mem.indexOfScalar(u8, cookie, '.') orelse return null;
    const e_payload = cookie[0..dot];
    const e_mac = cookie[dot + 1 ..];
    if (e_payload.len == 0 or e_mac.len == 0) return null;

    const dec = std.base64.url_safe_no_pad.Decoder;
    const payload_len = dec.calcSizeForSlice(e_payload) catch return null;
    const payload = try allocator.alloc(u8, payload_len);
    defer allocator.free(payload);
    dec.decode(payload, e_payload) catch return null;

    var mac_buf: [32]u8 = undefined;
    const mac_len = dec.calcSizeForSlice(e_mac) catch return null;
    if (mac_len != mac_buf.len) return null;
    dec.decode(&mac_buf, e_mac) catch return null;

    const expected = hmac(secret, payload);
    if (!std.crypto.timing_safe.eql([32]u8, mac_buf, expected)) return null;

    var parts = std.mem.splitScalar(u8, payload, '\n');
    const state = parts.next() orelse return null;
    const verifier = parts.next() orelse return null;
    const next = parts.next() orelse return null;
    if (parts.next() != null) return null;
    return .{
        .state = try allocator.dupe(u8, state),
        .verifier = try allocator.dupe(u8, verifier),
        .next = try allocator.dupe(u8, next),
    };
}

pub fn freeState(allocator: std.mem.Allocator, value: State) void {
    allocator.free(value.state);
    allocator.free(value.verifier);
    allocator.free(value.next);
}

/// Only same-origin paths may be carried through the login redirect: an
/// absolute URL here would turn the login endpoint into an open redirect.
pub fn safeNext(next: []const u8) []const u8 {
    if (next.len == 0 or next[0] != '/') return "/app";
    if (std.mem.startsWith(u8, next, "//")) return "/app";
    return next;
}

/// Derive the callback URL from the request when `--auth-oidc-redirect-url`
/// is not set. An ingress terminates TLS, so the forwarded headers win over
/// the plain HTTP request the process actually sees.
pub fn redirectUrl(
    allocator: std.mem.Allocator,
    configured: ?[]const u8,
    headers: anytype,
) ![]u8 {
    if (configured) |url| return allocator.dupe(u8, url);
    const proto = header(headers, "X-Forwarded-Proto") orelse "http";
    const host = header(headers, "X-Forwarded-Host") orelse header(headers, "Host") orelse "127.0.0.1";
    return std.fmt.allocPrint(allocator, "{s}://{s}/api/auth/oidc/callback", .{ proto, host });
}

fn header(headers: anytype, comptime name: []const u8) ?[]const u8 {
    return headers.get(name) orelse headers.get(&toLower(name));
}

fn toLower(comptime name: []const u8) [name.len]u8 {
    var out: [name.len]u8 = undefined;
    for (name, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

const testing = std.testing;

test "percentEncode leaves unreserved characters and escapes the rest" {
    const got = try percentEncode(testing.allocator, "a b/c?d=e&f");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("a%20b%2Fc%3Fd%3De%26f", got);
}

test "PKCE: a verifier is 43 chars and its challenge is deterministic" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const verifier = try newVerifier(testing.allocator, threaded.io());
    defer testing.allocator.free(verifier);
    try testing.expectEqual(@as(usize, 43), verifier.len);

    const first = try challengeFor(testing.allocator, verifier);
    defer testing.allocator.free(first);
    const second = try challengeFor(testing.allocator, verifier);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(first, second);
    try testing.expectEqual(@as(usize, 43), first.len);
}

test "PKCE: RFC 7636 appendix B vector" {
    const challenge = try challengeFor(testing.allocator, "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk");
    defer testing.allocator.free(challenge);
    try testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", challenge);
}

test "state: sign/verify round-trips and rejects tampering" {
    const value: State = .{ .state = "abc123", .verifier = "verifier-value", .next = "/app/chat?x=1" };
    const cookie = try signState(testing.allocator, "secret", value);
    defer testing.allocator.free(cookie);

    const decoded = (try verifyState(testing.allocator, "secret", cookie)).?;
    defer freeState(testing.allocator, decoded);
    try testing.expectEqualStrings(value.state, decoded.state);
    try testing.expectEqualStrings(value.verifier, decoded.verifier);
    try testing.expectEqualStrings(value.next, decoded.next);

    try testing.expect((try verifyState(testing.allocator, "other-secret", cookie)) == null);

    const tampered = try testing.allocator.dupe(u8, cookie);
    defer testing.allocator.free(tampered);
    tampered[0] = if (tampered[0] == 'A') 'B' else 'A';
    try testing.expect((try verifyState(testing.allocator, "secret", tampered)) == null);
}

test "safeNext only allows same-origin paths" {
    try testing.expectEqualStrings("/app", safeNext(""));
    try testing.expectEqualStrings("/app", safeNext("https://evil.example"));
    try testing.expectEqualStrings("/app", safeNext("//evil.example"));
    try testing.expectEqualStrings("/chat?x=1", safeNext("/chat?x=1"));
}

test "redirectUrl prefers the forwarded headers an ingress sets" {
    var headers = std.StringHashMap([]const u8).init(testing.allocator);
    defer headers.deinit();
    try headers.put("Host", "pabrik.example.com");
    try headers.put("X-Forwarded-Proto", "https");

    const derived = try redirectUrl(testing.allocator, null, headers);
    defer testing.allocator.free(derived);
    try testing.expectEqualStrings("https://pabrik.example.com/api/auth/oidc/callback", derived);

    const configured = try redirectUrl(testing.allocator, "https://fixed.example/cb", headers);
    defer testing.allocator.free(configured);
    try testing.expectEqualStrings("https://fixed.example/cb", configured);
}

test "buildAuthorizeUrl encodes every value" {
    const url = try buildAuthorizeUrl(
        testing.allocator,
        "https://id.example/login/oauth/authorize",
        "pabrik",
        "https://pabrik.example/api/auth/oidc/callback",
        "openid profile email",
        "st ate",
        "challenge",
    );
    defer testing.allocator.free(url);
    try testing.expect(std.mem.startsWith(u8, url, "https://id.example/login/oauth/authorize?response_type=code"));
    try testing.expect(std.mem.indexOf(u8, url, "scope=openid%20profile%20email") != null);
    try testing.expect(std.mem.indexOf(u8, url, "state=st%20ate") != null);
}
