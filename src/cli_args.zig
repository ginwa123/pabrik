// src/cli_args.zig Types the TOP-LEVEL `pabrik` command-line flags.

const std = @import("std");
const logger_mod = @import("modules/logger/Logger.zig");
const cli_flags = @import("cli/flags.zig");
const cli_parse = @import("cli/parse.zig");

pub const CliArgs = struct {
    /// `--host`: interface to bind (default 127.0.0.1; a container sets 0.0.0.0).
    host: ?[]const u8 = null,
    /// `--port`.
    port: ?u16 = null,
    /// `--static-dir`.
    static_dir: ?[]const u8 = null,
    /// `--no-static-dir`: serve the API only, no static files at `/`.
    no_static_dir: bool = false,
    /// `--http2 h2c`.
    enable_h2c: bool = false,
    /// `--tls <cert.pem> <key.pem>` (allocator-owned, process lifetime), or the pair `tls_selfsigned` generates / reuses in the app data dir.
    tls_cert_path: ?[]const u8 = null,
    tls_key_path: ?[]const u8 = null,
    /// `--tls-selfsigned` generates (first run) or reuses a self-signed pair in the app data dir.
    tls_selfsigned: bool = false,
    /// Opt-in auth (`--auth`): login enforcement (login page + session cookie + middleware).
    auth_enabled: bool = false,
    /// OIDC single sign-on (`--auth-oidc-*`). Set together, they imply `--auth`.
    oidc_issuer: ?[]const u8 = null,
    oidc_client_id: ?[]const u8 = null,
    oidc_client_secret: ?[]const u8 = null,
    /// Optional override; otherwise the callback URL is derived from the request.
    oidc_redirect_url: ?[]const u8 = null,
    /// Space-separated scopes; defaults to `openid profile email`.
    oidc_scopes: ?[]const u8 = null,
    /// Endpoint overrides: an ingress-facing authorize URL plus in-cluster token/userinfo URLs when the pod cannot reach the public origin.
    oidc_authorization_url: ?[]const u8 = null,
    oidc_token_url: ?[]const u8 = null,
    oidc_userinfo_url: ?[]const u8 = null,
    /// `--saas`: every workspace runs in its own microVM (Linux + KVM only).
    saas: bool = false,
    /// `-h` / `--help` was seen.
    help_requested: bool = false,
};

/// Which flag was rejected.
pub const FailureKind = enum {
    missing_port_value,
    invalid_port_value,
    missing_static_dir_value,
    invalid_http2_mode,
    missing_tls_cert_path,
    missing_tls_key_path,
};

/// What `parse` rejected, in enough detail to print the message.
pub const Failure = struct {
    kind: FailureKind,
    /// The offending word — the `--http2` mode, or the cert path given to a one-armed `--tls`.
    value: []const u8 = "",
};

pub const ParseError = error{OutOfMemory};

/// Parse `args` (argv WITHOUT argv[0]) into `out`, which is reset to its defaults first.
pub fn parse(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    out: *CliArgs,
) ParseError!?Failure {
    const opts: cli_parse.Options = .{
        .scope = .global,
        .reject_unknown = false,
        .dupe_text = true,
    };
    const failure = (try cli_parse.parse(CliArgs, opts, allocator, args, out, null)) orelse {
        // Help wins over everything to its right, exactly as it did when the scan was inline here: `pabrik --help --port abc` prints usage and exits 0 rather than …
        if (out.help_requested) printUsage();
        return null;
    };
    return switch (failure.kind) {
        .missing_value => .{ .kind = missingKind(failure.field), .value = failure.value },
        .invalid_value => .{
            .kind = if (std.mem.eql(u8, failure.field, "port")) .invalid_port_value else .invalid_http2_mode,
            .value = failure.value,
        },
        .unknown_flag => .{ .kind = .invalid_port_value },
    };
}

/// The sentence a missing value needs depends on which flag wanted it.
fn missingKind(field: []const u8) FailureKind {
    if (std.mem.eql(u8, field, "port")) return .missing_port_value;
    if (std.mem.eql(u8, field, "tls_cert_path")) return .missing_tls_cert_path;
    if (std.mem.eql(u8, field, "tls_key_path")) return .missing_tls_key_path;
    return .missing_static_dir_value;
}

/// Print the user-facing message for a `Failure`.
pub fn reportFailure(f: Failure) void {
    switch (f.kind) {
        .missing_port_value => std.log.err("Error: --port requires a value", .{}),
        .invalid_port_value => std.log.err("Error: invalid port number", .{}),
        .missing_static_dir_value => std.log.err("Error: --static-dir requires a value", .{}),
        .invalid_http2_mode => std.log.err("Error: --http2 expects h2c or off (got {s})", .{f.value}),
        .missing_tls_cert_path => std.log.err("Error: --tls requires <cert.pem> <key.pem> (no cert path given)", .{}),
        .missing_tls_key_path => std.log.err("Error: --tls <cert.pem> <key.pem>: no key path given (cert={s})", .{f.value}),
    }
}

pub fn printUsage() void {
    logger_mod.debugPrint("Usage: pabrik [flags]\n", .{});
    logger_mod.debugPrint("{s}", .{cli_flags.usageBlock(.global, "")});
    logger_mod.debugPrint("Database backend (default: the one this build compiled in, sqlite):\n", .{});
    logger_mod.debugPrint("{s}", .{cli_flags.usageBlock(.db_target, "")});
    logger_mod.debugPrint("Database policy (defaults are tuned for low RAM; override to trade RAM for throughput):\n", .{});
    logger_mod.debugPrint("{s}", .{cli_flags.usageBlock(.db, "")});
}

const testing = std.testing;

/// Free the allocator-owned slices a successful `parse` may have produced, so `testing.allocator`'s leak check is meaningful.
fn freeParsed(allocator: std.mem.Allocator, args: CliArgs) void {
    if (args.host) |v| allocator.free(v);
    if (args.static_dir) |v| allocator.free(v);
    if (args.tls_cert_path) |v| allocator.free(v);
    if (args.tls_key_path) |v| allocator.free(v);
    if (args.oidc_issuer) |v| allocator.free(v);
    if (args.oidc_client_id) |v| allocator.free(v);
    if (args.oidc_client_secret) |v| allocator.free(v);
    if (args.oidc_redirect_url) |v| allocator.free(v);
    if (args.oidc_scopes) |v| allocator.free(v);
    if (args.oidc_authorization_url) |v| allocator.free(v);
    if (args.oidc_token_url) |v| allocator.free(v);
    if (args.oidc_userinfo_url) |v| allocator.free(v);
}

/// `parse` succeeding, with its result bound to `out`.
fn ok(argv: []const []const u8, out: *CliArgs) !void {
    if (try parse(testing.allocator, argv, out)) |f| {
        std.debug.print("\n!! expected {d}-arg argv to parse, got {s} !!\n", .{
            argv.len,
            @tagName(f.kind),
        });
        return error.UnexpectedParseFailure;
    }
}

/// `parse` failing, with the kind of failure bound.
fn rejects(argv: []const []const u8, expected: FailureKind) !void {
    var out: CliArgs = .{};
    defer freeParsed(testing.allocator, out);
    const f = (try parse(testing.allocator, argv, &out)) orelse {
        std.debug.print("\n!! expected {d}-arg argv to be rejected, it parsed !!\n", .{argv.len});
        return error.ExpectedRejection;
    };
    try testing.expectEqual(expected, f.kind);
}

test "parse: no arguments yields the documented defaults" {
    var args: CliArgs = .{};
    defer freeParsed(testing.allocator, args);
    try ok(&.{}, &args);
    try testing.expectEqual(@as(?[]const u8, null), args.host);
    try testing.expectEqual(@as(?u16, null), args.port);
    try testing.expectEqual(@as(?[]const u8, null), args.static_dir);
    try testing.expectEqual(false, args.no_static_dir);
    try testing.expectEqual(false, args.enable_h2c);
    try testing.expectEqual(@as(?[]const u8, null), args.tls_cert_path);
    try testing.expectEqual(@as(?[]const u8, null), args.tls_key_path);
    try testing.expectEqual(false, args.tls_selfsigned);
    try testing.expectEqual(false, args.auth_enabled);
    try testing.expectEqual(false, args.saas);
    try testing.expectEqual(false, args.help_requested);
    try testing.expectEqual(@as(?[]const u8, null), args.oidc_issuer);
    try testing.expectEqual(@as(?[]const u8, null), args.oidc_client_id);
    try testing.expectEqual(@as(?[]const u8, null), args.oidc_client_secret);
    try testing.expectEqual(@as(?[]const u8, null), args.oidc_redirect_url);
    try testing.expectEqual(@as(?[]const u8, null), args.oidc_scopes);
}

test "parse: --host and the OIDC flags store their values" {
    const argv = [_][]const u8{
        "--host",                        "0.0.0.0",
        "--auth-oidc-issuer",            "https://casdoor.example.com",
        "--auth-oidc-client-id",         "pabrik",
        "--auth-oidc-client-secret",     "s3cret",
        "--auth-oidc-redirect-url",      "https://pabrik.example.com/api/auth/oidc/callback",
        "--auth-oidc-scopes",            "openid email",
        "--auth-oidc-authorization-url", "https://casdoor.example.com/login/oauth/authorize",
        "--auth-oidc-token-url",         "http://casdoor.casdoor.svc.cluster.local:8000/api/login/oauth/access_token",
        "--auth-oidc-userinfo-url",      "http://casdoor.casdoor.svc.cluster.local:8000/api/userinfo",
    };
    var args: CliArgs = .{};
    defer freeParsed(testing.allocator, args);
    try ok(&argv, &args);
    try testing.expectEqualStrings("0.0.0.0", args.host.?);
    try testing.expectEqualStrings("https://casdoor.example.com", args.oidc_issuer.?);
    try testing.expectEqualStrings("pabrik", args.oidc_client_id.?);
    try testing.expectEqualStrings("s3cret", args.oidc_client_secret.?);
    try testing.expectEqualStrings("https://pabrik.example.com/api/auth/oidc/callback", args.oidc_redirect_url.?);
    try testing.expectEqualStrings("openid email", args.oidc_scopes.?);
    try testing.expectEqualStrings("https://casdoor.example.com/login/oauth/authorize", args.oidc_authorization_url.?);
    try testing.expectEqualStrings("http://casdoor.casdoor.svc.cluster.local:8000/api/login/oauth/access_token", args.oidc_token_url.?);
    try testing.expectEqualStrings("http://casdoor.casdoor.svc.cluster.local:8000/api/userinfo", args.oidc_userinfo_url.?);
}

test "parse: --port, --static-dir and --auth are read in any order" {
    const argv = [_][]const u8{ "--auth", "--static-dir", "/tmp/webapp", "--port", "9999" };
    var args: CliArgs = .{};
    defer freeParsed(testing.allocator, args);
    try ok(&argv, &args);
    try testing.expectEqual(@as(?u16, 9999), args.port);
    try testing.expectEqualStrings("/tmp/webapp", args.static_dir.?);
    try testing.expectEqual(true, args.auth_enabled);
}

test "parse: --port 0 is preserved so the free-port picker runs later" {
    // `port == 0` must survive parsing — main.zig turns it into a concrete free port via web_port.pickFreePort, and a parser that collapsed it to null would silently …
    var args: CliArgs = .{};
    defer freeParsed(testing.allocator, args);
    try ok(&.{ "--port", "0" }, &args);
    try testing.expectEqual(@as(?u16, 0), args.port.?);
}

test "parse: last --port wins" {
    var args: CliArgs = .{};
    defer freeParsed(testing.allocator, args);
    try ok(&.{ "--port", "8081", "--port", "9000" }, &args);
    try testing.expectEqual(@as(?u16, 9000), args.port);
}

test "parse: --port rejects a missing, non-numeric, and out-of-range value" {
    try rejects(&.{"--port"}, .missing_port_value);
    try rejects(&.{ "--port", "abc" }, .invalid_port_value);
    // Out of range for u16 — parseInt fails rather than wrapping silently.
    try rejects(&.{ "--port", "70000" }, .invalid_port_value);
}

test "parse: --static-dir copies the value instead of aliasing argv" {
    var backing = [_]u8{ '/', 't', 'm', 'p', '/', 'w', 'e', 'b' };
    const argv = [_][]const u8{ "--static-dir", &backing };
    var args: CliArgs = .{};
    defer freeParsed(testing.allocator, args);
    try ok(&argv, &args);
    try testing.expectEqualStrings("/tmp/web", args.static_dir.?);
    // Mutating the argument buffer must NOT change what was parsed.
    backing[0] = 'X';
    try testing.expectEqualStrings("/tmp/web", args.static_dir.?);
    try rejects(&.{"--static-dir"}, .missing_static_dir_value);
}

test "parse: --no-static-dir is independent of --static-dir, in either order" {
    // `zig build run` appends `--static-dir src/apps/desktop/dist`, so the opt-out has to be readable from the same argv — and has to win regardless of where it …
    var flag_first: CliArgs = .{};
    defer freeParsed(testing.allocator, flag_first);
    try ok(&.{ "--no-static-dir", "--static-dir", "/tmp/webapp" }, &flag_first);
    try testing.expectEqual(true, flag_first.no_static_dir);
    try testing.expectEqualStrings("/tmp/webapp", flag_first.static_dir.?);

    var flag_last: CliArgs = .{};
    defer freeParsed(testing.allocator, flag_last);
    try ok(&.{ "--static-dir", "/tmp/webapp", "--no-static-dir" }, &flag_last);
    try testing.expectEqual(true, flag_last.no_static_dir);
    try testing.expectEqualStrings("/tmp/webapp", flag_last.static_dir.?);
}

test "parse: bare --http2 means h2c, explicit off disables it" {
    var on: CliArgs = .{};
    defer freeParsed(testing.allocator, on);
    try ok(&.{"--http2"}, &on);
    try testing.expectEqual(true, on.enable_h2c);

    var off: CliArgs = .{};
    defer freeParsed(testing.allocator, off);
    try ok(&.{ "--http2", "off" }, &off);
    try testing.expectEqual(false, off.enable_h2c);

    var explicit: CliArgs = .{};
    defer freeParsed(testing.allocator, explicit);
    try ok(&.{ "--http2", "h2c" }, &explicit);
    try testing.expectEqual(true, explicit.enable_h2c);
}

test "parse: --http2 rejects an unknown mode and eats the next word" {
    try rejects(&.{ "--http2", "on" }, .invalid_http2_mode);
    // `--http2` unconditionally consumes the following word, so `--auth` after it is read as the MODE, not as a flag.
    try rejects(&.{ "--http2", "--auth" }, .invalid_http2_mode);
}

test "parse: --http2's failure names the offending mode" {
    var out: CliArgs = .{};
    defer freeParsed(testing.allocator, out);
    const f = (try parse(testing.allocator, &.{ "--http2", "gRPC" }, &out)).?;
    try testing.expectEqualStrings("gRPC", f.value);
}

test "parse: --tls takes cert AND key, in that order" {
    const argv = [_][]const u8{ "--tls", "/tmp/cert.pem", "/tmp/key.pem" };
    var args: CliArgs = .{};
    defer freeParsed(testing.allocator, args);
    try ok(&argv, &args);
    try testing.expectEqualStrings("/tmp/cert.pem", args.tls_cert_path.?);
    try testing.expectEqualStrings("/tmp/key.pem", args.tls_key_path.?);
    try testing.expectEqual(false, args.tls_selfsigned);
}

test "parse: --tls with only one path fails instead of half-configuring TLS" {
    try rejects(&.{"--tls"}, .missing_tls_cert_path);
    var out: CliArgs = .{};
    defer freeParsed(testing.allocator, out);
    const f = (try parse(testing.allocator, &.{ "--tls", "/tmp/cert.pem" }, &out)).?;
    try testing.expectEqual(FailureKind.missing_tls_key_path, f.kind);
    // The message echoes the cert that WAS given, so the user can tell which of two --tls flags was short.
    try testing.expectEqualStrings("/tmp/cert.pem", f.value);
}

test "parse: --tls-selfsigned and --auth are independent booleans" {
    const argv = [_][]const u8{ "--tls-selfsigned", "--auth" };
    var args: CliArgs = .{};
    defer freeParsed(testing.allocator, args);
    try ok(&argv, &args);
    try testing.expectEqual(true, args.tls_selfsigned);
    try testing.expectEqual(true, args.auth_enabled);
    try testing.expectEqual(@as(?[]const u8, null), args.tls_cert_path);
}

test "parse: --help stops scanning, so a bad flag to its right is never seen" {
    const argv = [_][]const u8{ "--auth", "--help", "--port", "abc" };
    var args: CliArgs = .{};
    defer freeParsed(testing.allocator, args);
    try ok(&argv, &args);
    try testing.expectEqual(true, args.help_requested);
    // `--auth` was scanned BEFORE the help flag, so it survives; the bad `--port` after it is never reached.
    try testing.expectEqual(true, args.auth_enabled);
    try testing.expectEqual(@as(?u16, null), args.port);
}

test "parse: unknown arguments are ignored, not rejected" {
    const argv = [_][]const u8{ "--not-a-flag", "--auth", "stray", "--port", "8080" };
    var args: CliArgs = .{};
    defer freeParsed(testing.allocator, args);
    try ok(&argv, &args);
    try testing.expectEqual(true, args.auth_enabled);
    try testing.expectEqual(@as(?u16, 8080), args.port);
}

test "parse: out is RESET between calls, so a second parse cannot inherit" {
    var args: CliArgs = .{};
    defer freeParsed(testing.allocator, args);
    try ok(&.{ "--auth", "--port", "9999" }, &args);
    try testing.expectEqual(true, args.auth_enabled);
    // Same `out` reused with a flag-free argv: nothing may leak across.
    try ok(&.{}, &args);
    try testing.expectEqual(false, args.auth_enabled);
    try testing.expectEqual(@as(?u16, null), args.port);
}

test "parse: --saas is off by default and independent of --auth" {
    var off: CliArgs = .{};
    defer freeParsed(testing.allocator, off);
    try ok(&.{}, &off);
    try testing.expectEqual(false, off.saas);

    var both: CliArgs = .{};
    defer freeParsed(testing.allocator, both);
    try ok(&.{ "--saas", "--auth" }, &both);
    try testing.expectEqual(true, both.saas);
    try testing.expectEqual(true, both.auth_enabled);

    // `--saas` alone stays `--saas` here: implying `--auth` is the boot path's job, because only it knows whether the platform can honour it.
    var saas_only: CliArgs = .{};
    defer freeParsed(testing.allocator, saas_only);
    try ok(&.{"--saas"}, &saas_only);
    try testing.expectEqual(true, saas_only.saas);
    try testing.expectEqual(false, saas_only.auth_enabled);
}
