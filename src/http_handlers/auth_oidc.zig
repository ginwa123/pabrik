//! Casdoor (or any OIDC provider) single sign-on for `--auth` mode. Three open endpoints, registered beside the password login: GET /api/auth/oidc/status    -> { enabled }   (the web app hides the button) GET /api/auth/oidc/login     -> 302 to the provider (state + PKCE in a cookie) GET /api/auth/oidc/callback  -> exchange code, provision user, mint session The identity is read from the provider's userinfo endpoint (a back-channel call with the access token), falling back to the id_token claims when the provider has no userinfo endpoint. The local `pabrik_session` cookie is the same one password login mints, so everything downstream (middleware, per-user isolation) is unchanged.

const std = @import("std");
const pabrikcore = @import("pabrikcore");
const gserverz = pabrikcore.gserverz;
const http_response = @import("http_response.zig");
const auth_common = @import("auth_common.zig");
const oidc = @import("../modules/config/oidc.zig");
const provisioning = @import("workspace_provisioning.zig");
const workspace_vm = @import("../modules/agent/loop/workspace_vm.zig");
const runtime_mode = @import("../runtime_mode.zig");
const http_client = @import("kabelweb").client;

pub const state_cookie = "pabrik_oidc_state";
const state_cookie_max_age = 600;
const http_timeout_ms = 15_000;

const TokenResponse = struct {
    access_token: []const u8 = "",
    id_token: []const u8 = "",
    token_type: []const u8 = "Bearer",
};

const Claims = struct {
    sub: ?[]const u8 = null,
    email: ?[]const u8 = null,
    name: ?[]const u8 = null,
    preferred_username: ?[]const u8 = null,
};

fn oidcConfig() ?oidc.OidcConfig {
    const di = pabrikcore.getSingleton() catch return null;
    return di.auth_oidc;
}

fn isSecure(headers: anytype) bool {
    const proto = headers.get("X-Forwarded-Proto") orelse headers.get("x-forwarded-proto");
    return if (proto) |p| std.ascii.eqlIgnoreCase(p, "https") else false;
}

fn cookieValue(allocator: std.mem.Allocator, value: []const u8, secure: bool) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}={s}; Path=/; HttpOnly; SameSite=Lax; Max-Age={d}{s}",
        .{ state_cookie, value, state_cookie_max_age, if (secure) "; Secure" else "" },
    );
}

fn failRedirect(res: gserverz.HttpResponse, reason: []const u8) !gserverz.HttpResponse {
    // The browser only sees `/login?error=...`; this line is what makes a
    // failed SSO attempt diagnosable from `kubectl logs`.
    std.log.warn("auth_oidc: sign-in failed: {s}", .{reason});
    const location = try std.fmt.allocPrint(res.allocator, "/login?error={s}", .{reason});
    return res.redirect(location);
}

/// `GET /api/auth/oidc/status` — lets the login page decide whether to show the SSO button. Always 200; `enabled` is false without OIDC configuration.
pub fn authOidcStatusHandler(
    ctx: gserverz.HttpContext,
    req: gserverz.HttpRequest,
    res: gserverz.HttpResponse,
) !gserverz.HttpResponse {
    _ = req;
    const enabled = oidcConfig() != null;
    const data = try std.json.Stringify.valueAlloc(ctx.allocator, .{ .enabled = enabled }, .{});
    return res.jsonResponse(.{ .status_code = 200, .data = data });
}

/// `GET /api/auth/oidc/login?next=/app` — mint state + PKCE, then redirect.
pub fn authOidcLoginHandler(
    ctx: gserverz.HttpContext,
    req: gserverz.HttpRequest,
    res: gserverz.HttpResponse,
) !gserverz.HttpResponse {
    const allocator = ctx.allocator;
    const cfg = oidcConfig() orelse return failRedirect(res, "oidc_not_configured");

    const discovery = getDiscovery(allocator) catch return failRedirect(res, "oidc_discovery_failed");

    const state = try oidc.newState(allocator, ctx.io);
    const verifier = try oidc.newVerifier(allocator, ctx.io);
    const challenge = try oidc.challengeFor(allocator, verifier);
    const next = oidc.safeNext(req.query.get("next") orelse "");
    const signed = try oidc.signState(allocator, cfg.client_secret, .{
        .state = state,
        .verifier = verifier,
        .next = next,
    });
    const redirect_uri = try oidc.redirectUrl(allocator, cfg.redirect_url, req.headers);
    const url = try oidc.buildAuthorizeUrl(
        allocator,
        discovery.authorization_endpoint,
        cfg.client_id,
        redirect_uri,
        cfg.scopes,
        state,
        challenge,
    );
    const cookie = try cookieValue(allocator, signed, isSecure(req.headers));
    // NOTE: `redirect` has no prior headers to keep, but the cookie must be set on the response we return.
    return res.redirect(url).withHeader("Set-Cookie", cookie);
}

/// `GET /api/auth/oidc/callback?code=&state=` — finish the flow.
pub fn authOidcCallbackHandler(
    ctx: gserverz.HttpContext,
    req: gserverz.HttpRequest,
    res: gserverz.HttpResponse,
) !gserverz.HttpResponse {
    const allocator = ctx.allocator;
    const di = pabrikcore.getSingleton() catch return failRedirect(res, "oidc_failed");
    const cfg = di.auth_oidc orelse return failRedirect(res, "oidc_not_configured");

    if (req.query.get("error")) |_| return failRedirect(res, "oidc_denied");

    const cookie = auth_common.parseCookie(req.headers, state_cookie) orelse
        return failRedirect(res, "oidc_state_missing");
    const saved = (oidc.verifyState(allocator, cfg.client_secret, cookie) catch null) orelse
        return failRedirect(res, "oidc_state_invalid");
    const state = req.query.get("state") orelse return failRedirect(res, "oidc_state_missing");
    if (!std.mem.eql(u8, state, saved.state)) return failRedirect(res, "oidc_state_mismatch");
    const code = req.query.get("code") orelse return failRedirect(res, "oidc_code_missing");

    const discovery = getDiscovery(allocator) catch return failRedirect(res, "oidc_discovery_failed");
    const redirect_uri = try oidc.redirectUrl(allocator, cfg.redirect_url, req.headers);

    var client = http_client.Client.init(allocator);
    defer client.deinit();

    // ── code -> tokens ───────────────────────────────────────────────────────
    const e_code = try oidc.percentEncode(allocator, code);
    const e_redirect = try oidc.percentEncode(allocator, redirect_uri);
    const e_client_id = try oidc.percentEncode(allocator, cfg.client_id);
    const e_client_secret = try oidc.percentEncode(allocator, cfg.client_secret);
    const e_verifier = try oidc.percentEncode(allocator, saved.verifier);
    const form = try std.fmt.allocPrint(
        allocator,
        "grant_type=authorization_code&code={s}&redirect_uri={s}&client_id={s}&client_secret={s}&code_verifier={s}",
        .{ e_code, e_redirect, e_client_id, e_client_secret, e_verifier },
    );
    const token_resp = http_client.post(
        &client,
        discovery.token_endpoint,
        form,
        &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }},
        .{ .timeout_ms = http_timeout_ms, .connect_timeout_ms = 5_000 },
    ) catch |err| {
        std.log.warn("auth_oidc: token request failed: {s}", .{@errorName(err)});
        return failRedirect(res, "oidc_token_unreachable");
    };
    defer token_resp.deinit(allocator);
    if (token_resp.status_code < 200 or token_resp.status_code >= 300) {
        std.log.warn("auth_oidc: token endpoint returned HTTP {d}", .{token_resp.status_code});
        return failRedirect(res, "oidc_token_rejected");
    }
    const token = parseToken(allocator, token_resp.body) catch |err| {
        std.log.warn("auth_oidc: token response is not valid JSON: {s}", .{@errorName(err)});
        return failRedirect(res, "oidc_token_invalid");
    };
    if (token.access_token.len == 0 and token.id_token.len == 0)
        return failRedirect(res, "oidc_token_invalid");

    // ── tokens -> identity ──────────────────────────────────────────────────
    const info = fetchIdentity(allocator, &client, discovery, token) catch |err| {
        std.log.warn("auth_oidc: identity lookup failed: {s}", .{@errorName(err)});
        return failRedirect(res, "oidc_userinfo_failed");
    };

    // ── identity -> local user + session ────────────────────────────────────
    const user = upsertUser(allocator, ctx.io, di.db, info) catch |err| {
        std.log.warn("auth_oidc: user upsert failed for {s}: {s}", .{ info.email, @errorName(err) });
        return failRedirect(res, "oidc_user_failed");
    };
    if (!user.active) return failRedirect(res, "oidc_user_disabled");

    const raw_token = auth_common.mintSession(allocator, ctx.io, di.db, user.id) catch |err| {
        std.log.warn("auth_oidc: session mint failed for {s}: {s}", .{ user.id, @errorName(err) });
        return failRedirect(res, "oidc_session_failed");
    };

    // Same provisioning as password login: an account with no workspace would land on an empty sidebar.
    const provisioned = provisioning.ensureDefaultWorkspace(
        allocator,
        di.db,
        ctx.io,
        user.id,
        di.environment,
        workspace_vm.creationIsVm(runtime_mode.currentMode()),
    ) catch null;
    if (provisioned) |workspace| {
        var ws = workspace;
        ws.deinit(allocator);
    }

    const session_cookie = try auth_common.setCookieValue(allocator, raw_token);
    const next = oidc.safeNext(saved.next);
    return res.redirect(next).withHeader("Set-Cookie", session_cookie);
}

// ─── Provider calls ──────────────────────────────────────────────────────────

/// The provider endpoints, with `--auth-oidc-*-url` overrides applied. Discovery is fetched once and cached on the App; the strings live for the process. When all three endpoints are overridden no network call is needed.
fn getDiscovery(allocator: std.mem.Allocator) !oidc.Discovery {
    const di = try pabrikcore.getSingleton();
    const cfg = di.auth_oidc orelse return error.OidcNotConfigured;

    if (cfg.authorization_url != null and cfg.token_url != null and cfg.userinfo_url != null) {
        return .{
            .issuer = cfg.issuer,
            .authorization_endpoint = cfg.authorization_url.?,
            .token_endpoint = cfg.token_url.?,
            .userinfo_endpoint = cfg.userinfo_url.?,
        };
    }

    di.oidc_discovery_lock.lockUncancelable(di.io);
    defer di.oidc_discovery_lock.unlock(di.io);
    if (di.oidc_discovery) |cached| {
        var out = cached;
        if (cfg.authorization_url) |u| out.authorization_endpoint = u;
        if (cfg.token_url) |u| out.token_endpoint = u;
        if (cfg.userinfo_url) |u| out.userinfo_endpoint = u;
        return out;
    }

    const url = try oidc.discoveryUrl(allocator, cfg.issuer);
    var client = http_client.Client.init(allocator);
    defer client.deinit();
    const resp = http_client.get(&client, url, .{
        .timeout_ms = 10_000,
        .connect_timeout_ms = 5_000,
        .follow_redirects = true,
    }) catch return error.DiscoveryUnreachable;
    defer resp.deinit(allocator);
    if (resp.status_code != 200) return error.DiscoveryFailed;

    const parsed = oidc.parseDiscovery(di.allocator, resp.body) catch return error.DiscoveryInvalid;

    di.oidc_discovery = .{
        .issuer = try di.allocator.dupe(u8, parsed.issuer),
        .authorization_endpoint = try di.allocator.dupe(u8, parsed.authorization_endpoint),
        .token_endpoint = try di.allocator.dupe(u8, parsed.token_endpoint),
        .userinfo_endpoint = if (parsed.userinfo_endpoint) |u| try di.allocator.dupe(u8, u) else null,
    };
    var out = di.oidc_discovery.?;
    if (cfg.authorization_url) |u| out.authorization_endpoint = u;
    if (cfg.token_url) |u| out.token_endpoint = u;
    if (cfg.userinfo_url) |u| out.userinfo_endpoint = u;
    return out;
}

fn parseToken(allocator: std.mem.Allocator, body: []const u8) !TokenResponse {
    const parsed = try std.json.parseFromSliceLeaky(TokenResponse, allocator, body, .{
        .ignore_unknown_fields = true,
        // Same ownership rule as parseClaims: never alias the response body.
        .allocate = .alloc_always,
    });
    return parsed;
}

/// userinfo first (a back-channel call with the access token), id_token claims second (no signature check is needed: the token came straight from the provider's token endpoint, never from the browser).
fn fetchIdentity(
    allocator: std.mem.Allocator,
    client: *http_client.Client,
    discovery: oidc.Discovery,
    token: TokenResponse,
) !oidc.UserInfo {
    if (discovery.userinfo_endpoint) |endpoint| {
        const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token.access_token});
        const resp = client.perform(.{
            .method = .GET,
            .url = endpoint,
            .headers = &.{.{ .name = "Authorization", .value = auth_header }},
        }, .{ .timeout_ms = http_timeout_ms, .connect_timeout_ms = 5_000 }) catch null;
        if (resp) |r| {
            defer r.deinit(allocator);
            if (r.status_code >= 200 and r.status_code < 300) {
                const claims: ?Claims = parseClaims(allocator, r.body) catch null;
                if (claims) |c| {
                    const info: ?oidc.UserInfo = toUserInfo(allocator, c) catch null;
                    if (info) |i| return i;
                }
            } else {
                std.log.warn("auth_oidc: userinfo endpoint returned HTTP {d}", .{r.status_code});
            }
        }
    }
    const claims = try claimsFromIdToken(allocator, token.id_token);
    return try toUserInfo(allocator, claims);
}

fn parseClaims(allocator: std.mem.Allocator, body: []const u8) !Claims {
    // alloc_always: the claims outlive the response body, and std.json would
    // otherwise leave unescaped strings pointing into it (use-after-free).
    return std.json.parseFromSliceLeaky(Claims, allocator, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

fn claimsFromIdToken(allocator: std.mem.Allocator, id_token: []const u8) !Claims {
    var parts = std.mem.splitScalar(u8, id_token, '.');
    _ = parts.next() orelse return error.InvalidIdToken;
    const payload = parts.next() orelse return error.InvalidIdToken;

    const dec = std.base64.url_safe_no_pad.Decoder;
    const len = dec.calcSizeForSlice(payload) catch return error.InvalidIdToken;
    const json = try allocator.alloc(u8, len);
    dec.decode(json, payload) catch return error.InvalidIdToken;
    return parseClaims(allocator, json);
}

fn toUserInfo(allocator: std.mem.Allocator, claims: Claims) !oidc.UserInfo {
    const subject = claims.sub orelse return error.NoSubject;
    const email = claims.email orelse claims.preferred_username orelse
        try std.fmt.allocPrint(allocator, "{s}@oidc.local", .{subject});
    const name = claims.name orelse claims.preferred_username orelse email;
    return .{ .subject = subject, .email = email, .name = name };
}

// ─── Local user ─────────────────────────────────────────────────────────────

const LocalUser = struct {
    id: []const u8,
    active: bool,
};

fn upsertUser(allocator: std.mem.Allocator, io: std.Io, db: *pabrikcore.database.Db, info: oidc.UserInfo) !LocalUser {
    if (findUserByEmail(allocator, db, info.email)) |user| {
        db.exec(
            allocator,
            "UPDATE users SET name = ?, last_login_at = " ++ pabrikcore.dialect.now_stamp_utc ++ " WHERE id = ?",
            &[_][]const u8{ info.name, user.id },
        ) catch {};
        return user;
    }

    const id = try newUserId(allocator, io);
    db.exec(
        allocator,
        "INSERT INTO users (id, email, name, password_hash, role, is_active) VALUES (?, ?, ?, '!disabled', 'user', 1)",
        &[_][]const u8{ id, info.email, info.name },
    ) catch {
        // Lost a race with another callback for the same email: the row exists now.
        if (findUserByEmail(allocator, db, info.email)) |user| return user;
        return error.UserInsertFailed;
    };
    return .{ .id = id, .active = true };
}

fn findUserByEmail(allocator: std.mem.Allocator, db: *pabrikcore.database.Db, email: []const u8) ?LocalUser {
    var q = db.query(
        allocator,
        "SELECT id, is_active FROM users WHERE lower(email) = lower(?)",
        &[_][]const u8{email},
    ) catch return null;
    defer q.deinit();
    const row = q.next() catch return null;
    const r = row orelse return null;
    defer r.deinit(allocator);
    if (r.values.len < 2) return null;
    return .{
        .id = allocator.dupe(u8, r.values[0]) catch return null,
        .active = !std.mem.eql(u8, r.values[1], "0"),
    };
}

fn newUserId(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var random: [16]u8 = undefined;
    io.random(&random);
    return std.fmt.allocPrint(allocator, "user_{x}", .{random});
}

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

test "parseToken reads access_token and tolerates extra fields" {
    const body =
        \\{"access_token":"abc","token_type":"Bearer","expires_in":3600,"id_token":"h.p.s"}
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const token = try parseToken(arena.allocator(), body);
    try testing.expectEqualStrings("abc", token.access_token);
    try testing.expectEqualStrings("h.p.s", token.id_token);
}

test "parseClaims copies strings out of the response body" {
    // Regression for the use-after-free: std.json's default alloc_if_needed
    // aliases the input for unescaped strings, and the userinfo body is freed
    // when the request returns. alloc_always must keep the claims independent.
    const body = try testing.allocator.dupe(u8, "{\"sub\":\"u1\",\"email\":\"a@b.c\"}");
    defer testing.allocator.free(body);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const claims = try parseClaims(arena.allocator(), body);
    const body_start = @intFromPtr(body.ptr);
    const body_end = body_start + body.len;
    for ([_][]const u8{ claims.sub.?, claims.email.? }) |value| {
        const ptr = @intFromPtr(value.ptr);
        try testing.expect(ptr < body_start or ptr >= body_end);
    }
}

test "claimsFromIdToken decodes the middle segment" {
    const payload = "{\"sub\":\"u1\",\"email\":\"a@b.c\",\"name\":\"A\"}";
    const enc = std.base64.url_safe_no_pad.Encoder;
    var buf: [128]u8 = undefined;
    const encoded = enc.encode(&buf, payload);
    const id_token = try std.fmt.allocPrint(testing.allocator, "e30.{s}.sig", .{encoded});
    defer testing.allocator.free(id_token);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const claims = try claimsFromIdToken(arena.allocator(), id_token);
    try testing.expectEqualStrings("u1", claims.sub.?);
    try testing.expectEqualStrings("a@b.c", claims.email.?);
}

test "toUserInfo falls back to preferred_username and a synthesized email" {
    const by_username = try toUserInfo(testing.allocator, .{ .sub = "u1", .preferred_username = "alice" });
    try testing.expectEqualStrings("alice", by_username.email);
    try testing.expectEqualStrings("alice", by_username.name);

    const synthesized = try toUserInfo(testing.allocator, .{ .sub = "u2" });
    defer testing.allocator.free(synthesized.email);
    try testing.expectEqualStrings("u2@oidc.local", synthesized.email);

    try testing.expectError(error.NoSubject, toUserInfo(testing.allocator, .{}));
}
