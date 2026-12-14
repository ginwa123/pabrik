//! `pabrik headless oidc` — exercise the OIDC helpers with no HTTP server.
//!
//! `discover` prints the provider metadata; `authorize-url` prints the exact
//! URL the browser is redirected to, using the same `modules/config/oidc.zig`
//! helpers as `/api/auth/oidc/login`.

const std = @import("std");
const oidc = @import("../modules/config/oidc.zig");
const args_mod = @import("args.zig");
const http_client = @import("kabelweb").client;

/// Returns one machine-readable line: a JSON object for `discover`, the URL
/// for `authorize-url`. The caller owns the returned slice.
pub fn run(allocator: std.mem.Allocator, io: std.Io, a: args_mod.OidcArgs) ![]u8 {
    // Everything except the returned line is temporary.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const tmp = arena.allocator();

    var client = http_client.Client.init(tmp);
    defer client.deinit();

    const url = try oidc.discoveryUrl(tmp, a.issuer);
    const resp = try http_client.get(&client, url, .{
        .timeout_ms = 10_000,
        .connect_timeout_ms = 5_000,
        .follow_redirects = true,
    });
    defer resp.deinit(tmp);
    if (resp.status_code != 200) return error.DiscoveryFailed;

    const discovery = try oidc.parseDiscovery(tmp, resp.body);
    return switch (a.op) {
        .discover => std.json.Stringify.valueAlloc(allocator, .{
            .issuer = discovery.issuer,
            .authorization_endpoint = discovery.authorization_endpoint,
            .token_endpoint = discovery.token_endpoint,
            .userinfo_endpoint = discovery.userinfo_endpoint,
        }, .{}),
        .authorize_url => blk: {
            const state = if (a.state.len > 0) a.state else try oidc.newState(tmp, io);
            const verifier = if (a.verifier.len > 0) a.verifier else try oidc.newVerifier(tmp, io);
            const challenge = try oidc.challengeFor(tmp, verifier);
            break :blk oidc.buildAuthorizeUrl(
                allocator,
                discovery.authorization_endpoint,
                a.client_id,
                a.redirect_uri,
                a.scope,
                state,
                challenge,
            );
        },
    };
}
